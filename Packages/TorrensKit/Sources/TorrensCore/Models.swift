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

    public var id: String { "\(serviceDate.yyyymmdd)-\(tripID)" }

    public init(
        tripID: Int, serviceDate: ServiceDate, route: RouteInfo, headsign: String, departure: Date, arrival: Date, boardStop: StopRef, alightStop: StopRef
    ) {
        self.tripID = tripID
        self.serviceDate = serviceDate
        self.route = route
        self.headsign = headsign
        self.departure = departure
        self.arrival = arrival
        self.boardStop = boardStop
        self.alightStop = alightStop
    }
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

    public init(id: UUID = UUID(), origin: Place, destination: Place, routeFilter: Set<String>? = nil, createdAt: Date = Date()) {
        self.id = id
        self.origin = origin
        self.destination = destination
        self.routeFilter = routeFilter
        self.createdAt = createdAt
    }

    /// The same trip in the other direction. Keeps the id; drops the route
    /// filter because routes often differ by direction.
    public func reversed() -> SavedTrip {
        SavedTrip(id: id, origin: destination, destination: origin, routeFilter: nil, createdAt: createdAt)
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
