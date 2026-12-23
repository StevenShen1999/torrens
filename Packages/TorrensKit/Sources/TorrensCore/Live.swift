import Foundation

/// Live data from the Torrens backend (`backend/README.md` has the HTTP
/// contract). Every call can fail; the timetable never depends on it.
///
/// Trip ids are only meaningful for one timetable, so calls that take them
/// also take the installed timetable's feed version.
public protocol LiveQuerying: Sendable {
    /// Live stop times for the given trips. Trips the feed does not mention
    /// are missing from the result.
    /// - Throws: `LiveError.outdatedTimetable` when the backend is on a newer
    ///   timetable than `feedVersion`.
    func predictions(feedVersion: Int, tripIDs: [Int]) async throws -> LivePredictions

    /// Vehicles running the given trips, or any trip of the given routes.
    /// - Throws: `LiveError.outdatedTimetable` as above.
    func vehicles(feedVersion: Int, tripIDs: [Int], routeIDs: [String]) async throws -> LiveVehicles

    /// Service alerts that name one of the given routes, stops or trips, plus
    /// network-wide ones, whatever their active period.
    func alerts(routeIDs: [String], stopIDs: [Int], tripIDs: [Int]) async throws -> LiveAlerts
}

public enum LiveError: Error, Equatable, Sendable {
    /// The backend serves a newer timetable than the one installed. Live
    /// data is unusable until the app updates; `current` is the newer version.
    case outdatedTimetable(current: Int)
    /// The backend could not be reached or answered with something unusable.
    case unavailable(String)
}

extension LiveError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .outdatedTimetable: "Live times need the newest timetable. Update it to see them."
        case .unavailable: "Live times are not available right now."
        }
    }
}

/// One stop of a trip in the live feed.
public struct LiveStopTime: Hashable, Sendable {
    /// The feed's own `stop_sequence`. NOT the bundle's 0-based sequence:
    /// match by `stopID` (see `LivePredictions.times(for:)`).
    public var sequence: Int
    public var stopID: Int
    public var arrival: Date?
    public var departure: Date?

    public init(sequence: Int, stopID: Int, arrival: Date? = nil, departure: Date? = nil) {
        self.sequence = sequence
        self.stopID = stopID
        self.arrival = arrival
        self.departure = departure
    }
}

public struct LivePredictions: Hashable, Sendable {
    /// When the feed was produced.
    public var asOf: Date
    /// Stop times by trip id, in the feed's order.
    public var trips: [Int: [LiveStopTime]]

    public init(asOf: Date, trips: [Int: [LiveStopTime]]) {
        self.asOf = asOf
        self.trips = trips
    }

    /// A live time further than this from the timetable's is for another
    /// day's run of the same trip id, and is ignored.
    public static let largestDeviation: TimeInterval = 6 * 3600

    /// The live departure from the ride's boarding stop and arrival at its
    /// alighting stop, each `nil` when the feed has nothing usable.
    ///
    /// Stops are matched by stop id, because the bundle renumbers stop
    /// sequences. On a loop a stop has two calls and may have two entries:
    /// the pair of entries nearest the ride's own timetabled times is the
    /// ride's, boarding before alighting. The feed often gives only one of
    /// arrival and departure, so each falls back to the other.
    public func times(for ride: Departure) -> (departure: Date?, arrival: Date?) {
        let match = match(for: ride)
        return (match.departure, match.arrival)
    }

    /// Whether the vehicle has left the ride's boarding stop: the feed lists
    /// the stops a trip has still to reach, and it lists the ride's
    /// alighting stop but no longer its boarding stop. A service that ran
    /// early is then gone, whatever the timetable says.
    public func hasLeft(_ ride: Departure) -> Bool {
        let match = match(for: ride)
        return match.arrival != nil && !match.listsBoardingStop
    }

    private func match(for ride: Departure) -> (departure: Date?, arrival: Date?, listsBoardingStop: Bool) {
        guard let stops = trips[ride.tripID] else { return (nil, nil, false) }
        /// The entries for a stop that could be this run's, each with how far
        /// its time is from the timetable's.
        func candidates(at stopID: Int, scheduled: Date, time: (LiveStopTime) -> Date?) -> [(index: Int, time: Date, off: TimeInterval)] {
            stops.indices.compactMap { index in
                guard stops[index].stopID == stopID, let live = time(stops[index]) else { return nil }
                let off = abs(live.timeIntervalSince(scheduled))
                return off <= Self.largestDeviation ? (index, live, off) : nil
            }
        }
        let boarding = candidates(at: ride.boardStop.id, scheduled: ride.departure) { $0.departure ?? $0.arrival }
        let alighting = candidates(at: ride.alightStop.id, scheduled: ride.arrival) { $0.arrival ?? $0.departure }
        var best: (departure: Date, arrival: Date, off: TimeInterval)?
        for board in boarding {
            for alight in alighting where board.index < alight.index {
                let off = board.off + alight.off
                if best.map({ off < $0.off }) ?? true { best = (board.time, alight.time, off) }
            }
        }
        if let best { return (best.departure, best.arrival, true) }
        // No entry for one end, or none in the right order: the vehicle has
        // passed the boarding stop, so the alighting stop is what is left.
        if let alight = alighting.min(by: { $0.off < $1.off }) {
            // An entry for the boarding stop after it is a loop's later call.
            let listed = boarding.contains { $0.index < alight.index }
            return (nil, alight.time, listed)
        }
        let board = boarding.min { $0.off < $1.off }
        return (board?.time, nil, board != nil)
    }
}

public struct LiveVehicle: Identifiable, Hashable, Sendable {
    public enum Status: String, Hashable, Sendable {
        case incoming
        case stopped
        case inTransit = "in_transit"
    }

    public var tripID: Int?
    public var routeID: String?
    public var coordinate: Coordinate
    /// Degrees clockwise from north.
    public var bearing: Double?
    /// Metres per second.
    public var speed: Double?
    /// The feed's `current_stop_sequence`, not the bundle's sequence.
    public var sequence: Int?
    public var stopID: Int?
    public var status: Status?
    /// When the vehicle reported this position.
    public var at: Date?
    public var label: String?

    public var id: String { label ?? tripID.map(String.init) ?? "\(coordinate.latitude),\(coordinate.longitude)" }

    public init(
        tripID: Int? = nil, routeID: String? = nil, coordinate: Coordinate, bearing: Double? = nil, speed: Double? = nil, sequence: Int? = nil,
        stopID: Int? = nil, status: Status? = nil, at: Date? = nil, label: String? = nil
    ) {
        self.tripID = tripID
        self.routeID = routeID
        self.coordinate = coordinate
        self.bearing = bearing
        self.speed = speed
        self.sequence = sequence
        self.stopID = stopID
        self.status = status
        self.at = at
        self.label = label
    }
}

public struct LiveVehicles: Hashable, Sendable {
    public var asOf: Date
    public var vehicles: [LiveVehicle]

    public init(asOf: Date, vehicles: [LiveVehicle]) {
        self.asOf = asOf
        self.vehicles = vehicles
    }
}

public struct LiveAlert: Identifiable, Hashable, Sendable {
    public struct Period: Hashable, Sendable {
        /// `nil` means "since always".
        public var start: Date?
        /// `nil` means "until further notice".
        public var end: Date?

        public init(start: Date? = nil, end: Date? = nil) {
            self.start = start
            self.end = end
        }
    }

    public var id: String
    public var header: String?
    public var description: String?
    public var url: URL?
    /// GTFS-Realtime cause name in lower case, for example `construction`.
    public var cause: String?
    /// GTFS-Realtime effect name in lower case, for example `detour`.
    public var effect: String?
    /// When the alert applies. Empty means always.
    public var periods: [Period]
    public var routeIDs: [String]
    public var stopIDs: [Int]
    public var tripIDs: [Int]
    /// The alert names no route, stop or trip.
    public var isNetworkWide: Bool

    public init(
        id: String, header: String? = nil, description: String? = nil, url: URL? = nil, cause: String? = nil, effect: String? = nil,
        periods: [Period] = [], routeIDs: [String] = [], stopIDs: [Int] = [], tripIDs: [Int] = [], isNetworkWide: Bool = false
    ) {
        self.id = id
        self.header = header
        self.description = description
        self.url = url
        self.cause = cause
        self.effect = effect
        self.periods = periods
        self.routeIDs = routeIDs
        self.stopIDs = stopIDs
        self.tripIDs = tripIDs
        self.isNetworkWide = isNetworkWide
    }

    /// Whether the alert applies at `date`. The backend returns alerts
    /// whatever their period, and its `as_of` is not reliable, so this is
    /// judged against the device clock.
    public func isActive(at date: Date) -> Bool {
        periods.isEmpty || periods.contains { ($0.start ?? .distantPast) <= date && date <= ($0.end ?? .distantFuture) }
    }
}

public struct LiveAlerts: Hashable, Sendable {
    public var asOf: Date
    public var alerts: [LiveAlert]

    public init(asOf: Date, alerts: [LiveAlert]) {
        self.asOf = asOf
        self.alerts = alerts
    }
}
