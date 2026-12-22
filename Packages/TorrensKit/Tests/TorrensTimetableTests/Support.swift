import Foundation
import SQLite3
import TorrensCore
import TorrensFixtures

@testable import TorrensTimetable

/// The mini fixture feed. `Tests/Fixtures/README.md` lists what it contains.
enum Mini {
    static let city = Place(id: 100, name: "City Station", detail: "1 North Tce, City", code: 10100, modes: [.train, .coach])
    static let midway = Place(id: 500, name: "Midway Station", isStation: true, modes: .train)
    static let hilltop = Place(id: 501, name: "Hilltop Station", isStation: true, modes: .train)
    static let farville = Place(id: 401, name: "Farville - Main St (General Store)", code: 80401, modes: .coach)

    static let hill = RouteInfo(id: "HILL", shortName: "HILL", longName: "Hilltop to City", mode: .train, colorHex: "509E2F", textColorHex: "FFFFFF")
    static let b1 = RouteInfo(id: "B1", shortName: "B1", longName: "City to Hilltop Interchange", mode: .bus, colorHex: "243E8C", textColorHex: "FFFFFF")
    static let b1x = RouteInfo(
        id: "B1X", shortName: "B1X", longName: "City to Hilltop Interchange (express)", mode: .bus, colorHex: "243E8C", textColorHex: "FFFFFF")
    static let c9 = RouteInfo(id: "C9", shortName: "C9", longName: "City to Farville", mode: .coach, colorHex: "90489A", textColorHex: "FFFFFF")

    /// A bus stop by id. Queries only look at a place's id.
    static func stop(_ id: Int) -> Place {
        Place(id: id, name: "Stop \(id)", modes: .bus)
    }

    static func timetable() throws -> SQLiteTimetable {
        try SQLiteTimetable(url: Fixtures.miniBundle)
    }
}

/// A wall-clock time in Adelaide, built without `AdelaideCalendar` so that the
/// expected values do not depend on the code under test.
func adelaide(_ yyyymmdd: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Australia/Adelaide")!
    let parts = DateComponents(year: yyyymmdd / 10000, month: yyyymmdd / 100 % 100, day: yyyymmdd % 100, hour: hour, minute: minute, second: second)
    return calendar.date(from: parts)!
}

func day(_ yyyymmdd: Int) -> ServiceDate {
    ServiceDate(yyyymmdd: yyyymmdd)
}

struct ScratchError: Error {
    var message: String
}

/// Runs `body` in a fresh temporary folder and removes it afterwards.
@discardableResult
func withScratchFolder<T>(_ body: (URL) async throws -> T) async throws -> T {
    let folder = FileManager.default.temporaryDirectory.appending(path: "torrens-timetable-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    return try await body(folder)
}

/// Runs `body` with a private copy of the mini bundle that `sql` has changed.
/// The fixture itself is never touched.
@discardableResult
func withChangedBundle<T>(_ sql: String, _ body: (URL) async throws -> T) async throws -> T {
    try await withScratchFolder { folder in
        let copy = folder.appending(path: "changed.sqlite")
        try FileManager.default.copyItem(at: Fixtures.miniBundle, to: copy)
        try execute(sql, at: copy)
        return try await body(copy)
    }
}

private func execute(_ sql: String, at url: URL) throws {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
        throw ScratchError(message: "cannot open \(url.path(percentEncoded: false))")
    }
    guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
        throw ScratchError(message: String(cString: sqlite3_errmsg(handle)))
    }
}
