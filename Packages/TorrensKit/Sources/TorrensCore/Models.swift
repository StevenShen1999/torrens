import Foundation

/// A kind of vehicle, from the GTFS `route_type`.
public enum Mode: Int, Codable, Sendable, CaseIterable {
    case tram = 0
    case train = 2
    case bus = 3
    case ferry = 4
    case coach = 701
    case schoolBus = 712

    /// Maps any GTFS route type, basic or extended, to a mode. Keep in step
    /// with `mode_bit` in `pipeline/torrens_pipeline/compile.py`.
    public init(routeType: Int) {
        switch routeType {
        case 0, 5, 900..<1000: self = .tram
        case 1, 2, 12, 100..<200, 400..<700: self = .train
        case 4, 1000..<1100, 1200: self = .ferry
        case 712: self = .schoolBus
        case 200..<300, 700..<800: self = .coach
        default: self = .bus
        }
    }

    public var set: ModeSet {
        switch self {
        case .tram: .tram
        case .train: .train
        case .bus: .bus
        case .ferry: .ferry
        case .coach: .coach
        case .schoolBus: .schoolBus
        }
    }
}

/// The modes serving a stop. Raw values match `stop.modes` in the bundle.
public struct ModeSet: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let tram = ModeSet(rawValue: 1)
    public static let train = ModeSet(rawValue: 2)
    public static let bus = ModeSet(rawValue: 4)
    public static let ferry = ModeSet(rawValue: 8)
    public static let coach = ModeSet(rawValue: 16)
    public static let schoolBus = ModeSet(rawValue: 32)
}

/// Somewhere a trip can start or end: a station (which stands for all of its
/// platforms) or a stop that has no parent. `id` is the GTFS `stop_id`, which
/// is stable across timetable updates.
public struct Place: Identifiable, Hashable, Codable, Sendable {
    public var id: Int
    public var name: String
    /// Street address or similar, when the feed has one.
    public var detail: String?
    /// The number printed on the stop. Stations have none.
    public var code: Int?
    public var isStation: Bool
    public var modes: ModeSet

    public init(id: Int, name: String, detail: String? = nil, code: Int? = nil, isStation: Bool = false, modes: ModeSet = []) {
        self.id = id
        self.name = name
        self.detail = detail
        self.code = code
        self.isStation = isStation
        self.modes = modes
    }
}

/// The physical stop a vehicle calls at. For a station this is one platform.
public struct StopRef: Hashable, Codable, Sendable {
    public var id: Int
    public var name: String
    public var detail: String?
    public var code: Int?

    public init(id: Int, name: String, detail: String? = nil, code: Int? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
        self.code = code
    }
}

public struct RouteInfo: Identifiable, Hashable, Codable, Sendable {
    /// GTFS `route_id` (e.g. "GLNELG"). Stable across timetable updates.
    public var id: String
    public var shortName: String
    public var longName: String
    public var mode: Mode
    /// Six hex digits without "#".
    public var colorHex: String?
    public var textColorHex: String?

    public init(id: String, shortName: String, longName: String, mode: Mode, colorHex: String? = nil, textColorHex: String? = nil) {
        self.id = id
        self.shortName = shortName
        self.longName = longName
        self.mode = mode
        self.colorHex = colorHex
        self.textColorHex = textColorHex
    }
}

/// One service you can catch from a trip's origin to its destination.
public struct Departure: Identifiable, Hashable, Sendable {
    /// GTFS `trip_id`. Only meaningful with the timetable's feed version.
    public var tripID: Int
    /// The service day the trip belongs to. A 00:20 train usually belongs to
    /// the previous day.
    public var serviceDate: ServiceDate
    public var route: RouteInfo
    public var headsign: String
    /// When it leaves `boardStop`.
    public var departure: Date
    /// When it reaches `alightStop`.
    public var arrival: Date
    public var boardStop: StopRef
    public var alightStop: StopRef
    /// 0-based position of `boardStop` in the trip, as `StopCall.sequence`.
    /// Tells the two visits apart when a loop route calls at a stop twice.
    public var boardSequence: Int
    /// 0-based position of `alightStop` in the trip.
    public var alightSequence: Int

    public var id: String { "\(serviceDate.yyyymmdd)-\(tripID)" }

    public init(
        tripID: Int, serviceDate: ServiceDate, route: RouteInfo, headsign: String, departure: Date, arrival: Date, boardStop: StopRef, alightStop: StopRef,
        boardSequence: Int = 0, alightSequence: Int = 0
    ) {
        self.tripID = tripID
        self.serviceDate = serviceDate
        self.route = route
        self.headsign = headsign
        self.departure = departure
        self.arrival = arrival
        self.boardStop = boardStop
        self.alightStop = alightStop
        self.boardSequence = boardSequence
        self.alightSequence = alightSequence
    }
}

/// A point on the map, in WGS84 degrees.
public struct Coordinate: Hashable, Codable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// A walk between two stops: at either end of a journey, or between two rides.
public struct Walk: Hashable, Sendable {
    public var from: StopRef
    public var to: StopRef
    /// Straight-line distance.
    public var metres: Int
    /// When you set off. `end` is `start` plus the walking time
    /// (`JourneyOptions.walkSecondsPerMetre` for each metre).
    public var start: Date
    public var end: Date

    public init(from: StopRef, to: StopRef, metres: Int, start: Date, end: Date) {
        self.from = from
        self.to = to
        self.metres = metres
        self.start = start
        self.end = end
    }
}

/// One part of a journey.
public enum Leg: Hashable, Sendable {
    /// One vehicle, from where you board to where you get off.
    case ride(Departure)
    case walk(Walk)

    public var start: Date {
        switch self {
        case .ride(let ride): ride.departure
        case .walk(let walk): walk.start
        }
    }

    public var end: Date {
        switch self {
        case .ride(let ride): ride.arrival
        case .walk(let walk): walk.end
        }
    }
}

/// A way to get from a trip's origin to its destination: one ride, or several
/// with changes of vehicle and short walks between stops.
public struct Journey: Identifiable, Hashable, Sendable {
    /// In order, never empty, with at least one ride. Two rides in a row mean
    /// a change at the same stop; the wait is the gap between their times.
    public var legs: [Leg]

    public init(legs: [Leg]) {
        self.legs = legs
    }

    /// A journey that is one direct service.
    public init(direct ride: Departure) {
        legs = [.ride(ride)]
    }

    public var rides: [Departure] {
        legs.compactMap { leg in
            if case .ride(let ride) = leg { ride } else { nil }
        }
    }

    /// How many times you change vehicle.
    public var changes: Int { max(rides.count - 1, 0) }

    /// When you have to set off: the start of the first walk or ride.
    public var departure: Date { legs.first?.start ?? .distantPast }

    /// When you get there: the end of the last ride or walk.
    public var arrival: Date { legs.last?.end ?? .distantPast }

    public var id: String {
        "\(Int(departure.timeIntervalSince1970))|" + rides.map(\.id).joined(separator: "+")
    }
}

/// What a journey search may use.
public struct JourneyOptions: Hashable, Sendable {
    /// The most changes of vehicle a journey may have.
    public var maxChanges: Int
    /// GTFS route ids. When set, only direct services on these routes are
    /// returned, with no walking: what a saved trip's route filter asks for.
    public var routes: Set<String>?

    public init(maxChanges: Int = 3, routes: Set<String>? = nil) {
        self.maxChanges = maxChanges
        self.routes = routes
    }

    /// The least time between getting off one vehicle and boarding the next,
    /// before any walking.
    public static let changeBufferSeconds = 120
    /// Walking pace. Links are straight lines, so this is deliberately slow.
    public static let walkSecondsPerMetre = 1.0
}

/// One stop of a service, for the full stop list.
public struct StopCall: Identifiable, Hashable, Sendable {
    /// 0-based position in the trip.
    public var sequence: Int
    public var stop: StopRef
    public var arrival: Date
    public var departure: Date
    public var canBoard: Bool
    public var canAlight: Bool

    public var id: Int { sequence }

    public init(sequence: Int, stop: StopRef, arrival: Date, departure: Date, canBoard: Bool = true, canAlight: Bool = true) {
        self.sequence = sequence
        self.stop = stop
        self.arrival = arrival
        self.departure = departure
        self.canBoard = canBoard
        self.canAlight = canAlight
    }
}

/// A trip the user saved. Stores places and route ids, never trip ids, so it
/// survives timetable updates.
public struct SavedTrip: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var origin: Place
    public var destination: Place
    /// GTFS route ids to show. `nil` means every route.
    public var routeFilter: Set<String>?
    public var createdAt: Date
    /// The name of the collection the trip is grouped under on the trips
    /// list, such as "Work". `nil` for a trip in no collection. A collection
    /// is the trips that carry its name: it exists while one does.
    public var collection: String?

    public init(
        id: UUID = UUID(), origin: Place, destination: Place, routeFilter: Set<String>? = nil, createdAt: Date = Date(), collection: String? = nil
    ) {
        self.id = id
        self.origin = origin
        self.destination = destination
        self.routeFilter = routeFilter
        self.createdAt = createdAt
        self.collection = collection
    }

    /// The same trip in the other direction. Keeps the id and the
    /// collection; drops the route filter because routes often differ by
    /// direction.
    public func reversed() -> SavedTrip {
        SavedTrip(id: id, origin: destination, destination: origin, routeFilter: nil, createdAt: createdAt, collection: collection)
    }

    /// A collection name as it is stored: without space around it, and
    /// `nil` when nothing is left.
    public static func collectionName(_ text: String?) -> String? {
        guard let name = text?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }
}

/// The stops of a line in one direction of travel, in the order a vehicle
/// reaches them.
public struct LineDirection: Identifiable, Hashable, Sendable {
    /// Where vehicles in this direction are heading, such as "City". Empty
    /// when the line's two directions serve the same places, which are then
    /// listed once.
    public var headsign: String
    public var stops: [Place]

    public var id: String { headsign }

    public init(headsign: String, stops: [Place]) {
        self.headsign = headsign
        self.stops = stops
    }
}

/// What the installed timetable covers.
public struct TimetableInfo: Hashable, Sendable {
    public var feedVersion: Int
    public var validFrom: ServiceDate
    public var validTo: ServiceDate
    public var schemaVersion: Int

    public init(feedVersion: Int, validFrom: ServiceDate, validTo: ServiceDate, schemaVersion: Int) {
        self.feedVersion = feedVersion
        self.validFrom = validFrom
        self.validTo = validTo
        self.schemaVersion = schemaVersion
    }
}
