import Foundation
import TorrensCore

/// Reads a timetable bundle (schema/bundle.sql) with the system SQLite.
///
/// Foundation stub: the `timetable` slice replaces this file. The type name
/// and `init(url:)` are fixed by the contract; the app target calls them.
public actor SQLiteTimetable: TimetableQuerying {
    /// Opens the bundle read-only. Throws `TorrensError.unsupportedSchema` if
    /// its schema version is not `BundleSchema.supportedVersion`, and
    /// `TorrensError.corruptBundle` if it cannot be read.
    public init(url: URL) throws {}

    public func info() async throws -> TimetableInfo { throw TorrensError.notImplemented }
    public func searchPlaces(matching text: String, limit: Int) async throws -> [Place] { throw TorrensError.notImplemented }
    public func place(id: Int) async throws -> Place? { throw TorrensError.notImplemented }
    public func destinations(from origin: Place) async throws -> [Place] { throw TorrensError.notImplemented }
    public func routes(from origin: Place, to destination: Place) async throws -> [RouteInfo] { throw TorrensError.notImplemented }
    public func departures(from origin: Place, to destination: Place, routes: Set<String>?, after: Date, limit: Int) async throws -> [Departure] {
        throw TorrensError.notImplemented
    }
    public func calls(tripID: Int, serviceDate: ServiceDate) async throws -> [StopCall] { throw TorrensError.notImplemented }
}
