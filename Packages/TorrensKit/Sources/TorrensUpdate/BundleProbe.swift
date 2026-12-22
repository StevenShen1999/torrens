import Foundation
import SQLite3
import TorrensCore

/// Looks inside a bundle file before it is installed.
enum BundleProbe {
    /// The schema version the bundle itself declares, in `meta`.
    ///
    /// The manifest states a schema version too, but the file is what the
    /// reader opens, so the file has the last word.
    ///
    /// - Throws: `TorrensError.corruptBundle` when the file is not a database
    ///   with a readable `meta.schema_version`.
    static func schemaVersion(of file: URL) throws -> Int {
        let unreadable = TorrensError.corruptBundle("The download is not a timetable file.")
        var database: OpaquePointer?
        defer { sqlite3_close_v2(database) }
        guard sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw unreadable }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT value FROM meta WHERE key = 'schema_version'"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
            let text = sqlite3_column_text(statement, 0), let version = Int(String(cString: text))
        else { throw unreadable }
        return version
    }
}
