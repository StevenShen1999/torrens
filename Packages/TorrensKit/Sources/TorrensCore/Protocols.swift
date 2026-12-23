import Foundation

/// Read access to an installed timetable bundle.
///
/// Rules every implementation follows:
/// - A place stands for itself plus its child stops (a station's platforms).
///   Results only ever contain top-level places, never children.
/// - Times are computed in Adelaide time (`AdelaideCalendar`).
/// - `destinations`, `routes` and `departures` cover direct services only: one
///   vehicle from origin to destination. `journeys` adds changes of vehicle.
public protocol TimetableQuerying: Sendable {
    func info() async throws -> TimetableInfo

    /// Top-level places whose name or stop code matches `text`, best match
    /// first. Places that no service calls at are left out. Empty text gives
    /// an empty result.
    func searchPlaces(matching text: String, limit: Int) async throws -> [Place]

    /// Lines whose number or code starts with `text` ("506" finds 506 and
    /// 506H, "gaw" finds GAW and GAWC), then lines whose name has it
    /// ("gawler", "outer harbor"). Case and punctuation are ignored. Best
    /// matches first, at most `limit`.
    func searchRoutes(matching text: String, limit: Int) async throws -> [RouteInfo]

    /// Every place a line serves, by direction of travel and in the order
    /// vehicles reach them. A station is listed once, not by platform. A
    /// line whose two directions serve the same places has one direction
    /// with an empty headsign. Empty for a route id the timetable lacks.
    func stops(onRoute routeID: String) async throws -> [LineDirection]

    /// The top-level place with this stop id, or `nil` if the timetable no
    /// longer has it. Used to re-check saved trips after an update.
    func place(id: Int) async throws -> Place?

    /// Every top-level place reachable from `origin` without changing
    /// vehicles, sorted by name. Never contains `origin` itself.
    func destinations(from origin: Place) async throws -> [Place]

    /// The routes with at least one direct service from `origin` to
    /// `destination` on any day, sorted by short name.
    func routes(from origin: Place, to destination: Place) async throws -> [RouteInfo]

    /// The next direct services leaving `origin` at or after `after` and
    /// calling later at `destination`, soonest first.
    ///
    /// Draws on the previous service day (trips running past midnight), the
    /// current one, and following days until `limit` is reached or the
    /// timetable ends. Respects boarding and alighting restrictions.
    /// - Parameter routes: GTFS route ids to include; `nil` means all.
    func departures(from origin: Place, to destination: Place, routes: Set<String>?, after: Date, limit: Int) async throws -> [Departure]

    /// Every stop of one service, in order. Empty if the trip is unknown.
    func calls(tripID: Int, serviceDate: ServiceDate) async throws -> [StopCall]

    /// The next journeys from `origin` to `destination` that set off at or
    /// after `after`, soonest first: direct services, and journeys with
    /// changes of vehicle and short walks between nearby stops.
    ///
    /// - A journey has at least one ride and at most `options.maxChanges`
    ///   changes. It may begin or end with a walk.
    /// - Between getting off one vehicle and boarding the next there are at
    ///   least `JourneyOptions.changeBufferSeconds`, plus the walking time
    ///   when the two stops differ.
    /// - A journey is left out when another sets off no earlier, arrives no
    ///   later and has no more changes, and when it takes more than twice
    ///   the quickest journey plus 30 minutes.
    /// - Every ride carries its `boardSequence` and `alightSequence`.
    /// - With `options.routes` set, the result is exactly the services
    ///   `departures` returns for those routes, each as a one-ride journey.
    /// - Service days, past-midnight trips and boarding restrictions are
    ///   handled as in `departures`.
    func journeys(from origin: Place, to destination: Place, options: JourneyOptions, after: Date, limit: Int) async throws -> [Journey]

    /// The line a service follows between two of its stops, for drawing on a
    /// map, from stop sequence `boardSequence` to `alightSequence` (0-based,
    /// as `StopCall.sequence`). It starts and ends where the line passes the
    /// two stops, which can be some metres from the stops' own positions
    /// (`coordinates(ofStops:)`). When the timetable has no line for the
    /// trip, the positions of the stops in between, in order. Empty if the
    /// trip or a sequence is unknown.
    func path(tripID: Int, serviceDate: ServiceDate, from boardSequence: Int, to alightSequence: Int) async throws -> [Coordinate]

    /// Where stops are, by stop id (a platform's or a place's). Ids the
    /// timetable does not have are missing from the result.
    func coordinates(ofStops ids: [Int]) async throws -> [Int: Coordinate]
}

public enum UpdateStatus: Hashable, Sendable {
    /// The installed timetable is the newest published one.
    case upToDate(feedVersion: Int)
    /// A newer timetable can be downloaded. `bytes` is the download size.
    case available(feedVersion: Int, bytes: Int)
}

/// Keeps the on-device timetable bundle current.
public protocol BundleUpdating: Sendable {
    /// The installed bundle file, or `nil` before the first download.
    func installedBundle() async -> URL?

    /// Fetches the manifest and compares it with what is installed.
    func check() async throws -> UpdateStatus

    /// Downloads, verifies and installs the newest bundle, then returns its
    /// file URL. The previous bundle stays in place if anything fails.
    /// `progress` is called with values from 0 to 1.
    func install(progress: (@Sendable (Double) -> Void)?) async throws -> URL
}

extension BundleUpdating {
    public func install() async throws -> URL { try await install(progress: nil) }
}

/// The published description of the newest bundle (`manifest.json`). Its JSON
/// keys are a public contract with the pipeline.
public struct BundleManifest: Codable, Hashable, Sendable {
    public var schemaVersion: Int
    public var feedVersion: Int
    /// First and last service day covered, as "YYYY-MM-DD".
    public var validFrom: String
    public var validTo: String
    /// ISO 8601 timestamp of the pipeline run.
    public var generatedAt: String
    public var bundle: File

    public struct File: Codable, Hashable, Sendable {
        /// Absolute, or relative to the manifest's own URL.
        public var url: String
        /// Size and SHA-256 (lowercase hex) of the compressed download.
        public var bytes: Int
        public var sha256: String
        /// Size and SHA-256 of the SQLite file after decompression.
        public var uncompressedBytes: Int
        public var uncompressedSHA256: String

        enum CodingKeys: String, CodingKey {
            case url, bytes, sha256
            case uncompressedBytes = "uncompressed_bytes"
            case uncompressedSHA256 = "uncompressed_sha256"
        }
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case feedVersion = "feed_version"
        case validFrom = "valid_from"
        case validTo = "valid_to"
        case generatedAt = "generated_at"
        case bundle
    }
}

public enum BundleSchema {
    /// The bundle schema version this app can read (see schema/bundle.sql).
    public static let supportedVersion = 2
}

public enum TorrensError: Error, Equatable, Sendable {
    case notImplemented
    /// The bundle or manifest uses a schema this app version cannot read.
    case unsupportedSchema(found: Int)
    case corruptBundle(String)
    case badManifest(String)
    /// The download did not match the manifest's size or checksum.
    case checksumMismatch
    case download(String)
}

extension TorrensError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notImplemented: "This isn't available yet."
        case .unsupportedSchema: "This timetable needs a newer version of the app."
        case .corruptBundle: "The timetable file is damaged. Download it again."
        case .badManifest: "The timetable server sent something unexpected."
        case .checksumMismatch: "The timetable download was incomplete. Try again."
        case .download(let reason): "Couldn't download the timetable. \(reason)"
        }
    }
}
