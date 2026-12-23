import Foundation

/// A small in-memory timetable for SwiftUI previews and view-model tests.
/// It mirrors the places of the mini fixture feed and invents a service every
/// 15 minutes, so results are predictable from the `after` date alone.
///
/// Trains serve City, Midway and Hilltop stations; buses serve King St and
/// the Hilltop Interchange. The interchange is a 150 m walk from Hilltop
/// Station, so a journey between a bus stop and a station needs that walk and
/// usually a change.
public struct PreviewTimetable: TimetableQuerying {
    public static let city = Place(id: 100, name: "City Station", detail: "1 North Tce, City", code: 10100, modes: [.train, .coach])
    public static let midway = Place(id: 500, name: "Midway Station", isStation: true, modes: .train)
    public static let hilltop = Place(id: 501, name: "Hilltop Station", isStation: true, modes: .train)
    public static let kingStreet = Place(id: 301, name: "Stop 1 King St - North side", detail: "10 King St, City", code: 10301, modes: .bus)
    public static let interchange = Place(id: 305, name: "Zone A Hilltop Interchange", detail: "Hilltop Shopping Centre, Hilltop", code: 10305, modes: .bus)

    public static let trainRoute = RouteInfo(
        id: "HILL", shortName: "HILL", longName: "Hilltop to City", mode: .train, colorHex: "509E2F", textColorHex: "FFFFFF")
    public static let busRoute = RouteInfo(
        id: "B1", shortName: "B1", longName: "City to Hilltop Interchange", mode: .bus, colorHex: "243E8C", textColorHex: "FFFFFF")

    /// Where the preview places are.
    public static let positions: [Int: Coordinate] = [
        100: Coordinate(latitude: -34.9211, longitude: 138.5958),
        500: Coordinate(latitude: -34.9600, longitude: 138.6200),
        501: Coordinate(latitude: -35.0000, longitude: 138.6400),
        301: Coordinate(latitude: -34.9260, longitude: 138.6000),
        305: Coordinate(latitude: -35.0010, longitude: 138.6412),
    ]
    /// The walk between Hilltop Station and the Hilltop Interchange.
    public static let changeWalkMetres = 150

    public var places: [Place]
    /// Minutes between invented services.
    public var headwayMinutes: Int
    /// Minutes from origin to destination.
    public var rideMinutes: Int
    /// When set, every call throws this error.
    public var failure: TorrensError?

    public init(
        places: [Place] = [city, midway, hilltop, kingStreet, interchange],
        headwayMinutes: Int = 15,
        rideMinutes: Int = 20,
        failure: TorrensError? = nil
    ) {
        self.places = places
        self.headwayMinutes = headwayMinutes
        self.rideMinutes = rideMinutes
        self.failure = failure
    }

    private func check() throws {
        if let failure { throw failure }
    }

    private func route(for origin: Place) -> RouteInfo {
        origin.modes.contains(.train) ? Self.trainRoute : Self.busRoute
    }

    public func info() async throws -> TimetableInfo {
        try check()
        return TimetableInfo(
            feedVersion: 9001, validFrom: ServiceDate(yyyymmdd: 20270104), validTo: ServiceDate(yyyymmdd: 20270430),
            schemaVersion: BundleSchema.supportedVersion)
    }

    public func searchPlaces(matching text: String, limit: Int) async throws -> [Place] {
        try check()
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        return Array(places.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.code.map(String.init)?.hasPrefix(query) == true }.prefix(limit))
    }

    public func searchRoutes(matching text: String, limit: Int) async throws -> [RouteInfo] {
        try check()
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        let found = [Self.busRoute, Self.trainRoute].filter {
            $0.shortName.lowercased().hasPrefix(query.lowercased()) || $0.longName.localizedCaseInsensitiveContains(query)
        }
        return Array(found.prefix(limit))
    }

    public func stops(onRoute routeID: String) async throws -> [LineDirection] {
        try check()
        switch routeID {
        case Self.trainRoute.id: return [LineDirection(headsign: "", stops: places.filter { $0.modes.contains(.train) })]
        case Self.busRoute.id:
            let stops = places.filter { !$0.modes.contains(.train) }
            return [
                LineDirection(headsign: stops.last?.name ?? "", stops: stops),
                LineDirection(headsign: stops.first?.name ?? "", stops: stops.reversed()),
            ]
        default: return []
        }
    }

    public func place(id: Int) async throws -> Place? {
        try check()
        return places.first { $0.id == id }
    }

    public func destinations(from origin: Place) async throws -> [Place] {
        try check()
        return places.filter { $0.id != origin.id && $0.modes.contains(.train) == origin.modes.contains(.train) }.sorted { $0.name < $1.name }
    }

    public func routes(from origin: Place, to destination: Place) async throws -> [RouteInfo] {
        try check()
        // No direct service joins a bus stop and a station.
        guard origin.modes.contains(.train) == destination.modes.contains(.train) else { return [] }
        return [route(for: origin)]
    }

    public func departures(from origin: Place, to destination: Place, routes: Set<String>?, after: Date, limit: Int) async throws -> [Departure] {
        try check()
        let route = route(for: origin)
        if let routes, !routes.contains(route.id) { return [] }
        let first = slot(atOrAfter: after)
        return (0..<limit).map { index in
            ride(from: origin, to: destination, leaving: first.addingTimeInterval(Double(index) * headway))
        }
    }

    private var headway: TimeInterval { TimeInterval(headwayMinutes * 60) }

    /// The first invented service time at or after `date`.
    private func slot(atOrAfter date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / headway).rounded(.up) * headway)
    }

    private func stopRef(_ place: Place) -> StopRef {
        StopRef(id: place.id, name: place.name, detail: place.detail, code: place.code)
    }

    /// The service from `origin` to `destination` leaving at `departure`. Its
    /// trip id is the departure time in minutes since 1970, and its stop
    /// sequences are the places' positions in `places`, as in `calls`.
    private func ride(from origin: Place, to destination: Place, leaving departure: Date) -> Departure {
        Departure(
            tripID: Int(departure.timeIntervalSince1970) / 60,
            serviceDate: AdelaideCalendar.serviceDate(for: departure),
            route: route(for: origin),
            headsign: destination.name,
            departure: departure,
            arrival: departure.addingTimeInterval(TimeInterval(rideMinutes * 60)),
            boardStop: stopRef(origin),
            alightStop: stopRef(destination),
            boardSequence: places.firstIndex { $0.id == origin.id } ?? 0,
            alightSequence: places.firstIndex { $0.id == destination.id } ?? 0
        )
    }

    public func journeys(from origin: Place, to destination: Place, options: JourneyOptions, after: Date, limit: Int) async throws -> [Journey] {
        try check()
        let isTrain = { (place: Place) in place.modes.contains(.train) }
        if isTrain(origin) == isTrain(destination) || options.routes != nil {
            // Same network, or a route filter: direct services only.
            guard isTrain(origin) == isTrain(destination) else { return [] }
            return try await departures(from: origin, to: destination, routes: options.routes, after: after, limit: limit).map(Journey.init(direct:))
        }
        guard options.maxChanges >= 1 else { return [] }

        // Across the two networks: ride to this side's end of the walk, walk,
        // then ride on. Either ride is skipped when the trip starts or ends
        // at the walk.
        let (near, far) = isTrain(origin) ? (Self.hilltop, Self.interchange) : (Self.interchange, Self.hilltop)
        let walkTime = Double(Self.changeWalkMetres) * JourneyOptions.walkSecondsPerMetre
        let buffer = TimeInterval(JourneyOptions.changeBufferSeconds)
        guard origin.id != near.id || destination.id != far.id else { return [] }

        return (0..<limit).map { index in
            var legs: [Leg] = []
            var walkStart: Date
            if origin.id == near.id {
                // Walk first, timed to arrive just before the onward service.
                let onward = slot(atOrAfter: after.addingTimeInterval(walkTime)).addingTimeInterval(Double(index) * headway)
                walkStart = onward.addingTimeInterval(-walkTime)
            } else {
                let first = ride(from: origin, to: near, leaving: slot(atOrAfter: after).addingTimeInterval(Double(index) * headway))
                legs.append(.ride(first))
                walkStart = first.arrival
            }
            let walk = Walk(from: stopRef(near), to: stopRef(far), metres: Self.changeWalkMetres, start: walkStart, end: walkStart.addingTimeInterval(walkTime))
            legs.append(.walk(walk))
            if destination.id != far.id {
                let earliest = legs.count == 1 ? walk.end : walk.end.addingTimeInterval(buffer)
                legs.append(.ride(ride(from: far, to: destination, leaving: slot(atOrAfter: earliest))))
            }
            return Journey(legs: legs)
        }
    }

    public func path(tripID: Int, serviceDate: ServiceDate, from boardSequence: Int, to alightSequence: Int) async throws -> [Coordinate] {
        try check()
        guard places.indices.contains(boardSequence), places.indices.contains(alightSequence) else { return [] }
        // The preview has no lines: straight from stop to stop.
        return [boardSequence, alightSequence].compactMap { Self.positions[places[$0].id] }
    }

    public func coordinates(ofStops ids: [Int]) async throws -> [Int: Coordinate] {
        try check()
        return Self.positions.filter { ids.contains($0.key) }
    }

    public func calls(tripID: Int, serviceDate: ServiceDate) async throws -> [StopCall] {
        try check()
        let start = Date(timeIntervalSince1970: TimeInterval(tripID * 60))
        let step = TimeInterval(rideMinutes * 60) / Double(max(places.count - 1, 1))
        return places.enumerated().map { index, place in
            let time = start.addingTimeInterval(Double(index) * step)
            return StopCall(
                sequence: index, stop: StopRef(id: place.id, name: place.name, detail: place.detail, code: place.code), arrival: time, departure: time)
        }
    }
}

/// A scriptable updater for previews and tests.
public actor PreviewUpdater: BundleUpdating {
    public var installed: URL?
    public var status: UpdateStatus
    public var failure: TorrensError?
    public private(set) var installCount = 0

    public init(installed: URL? = nil, status: UpdateStatus = .upToDate(feedVersion: 9001), failure: TorrensError? = nil) {
        self.installed = installed
        self.status = status
        self.failure = failure
    }

    public func set(status: UpdateStatus) { self.status = status }
    public func set(failure: TorrensError?) { self.failure = failure }

    public func installedBundle() async -> URL? { installed }

    public func check() async throws -> UpdateStatus {
        if let failure { throw failure }
        return status
    }

    public func install(progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        if let failure { throw failure }
        progress?(1)
        installCount += 1
        let url = installed ?? URL(fileURLWithPath: "/dev/null")
        installed = url
        if case .available(let version, _) = status { status = .upToDate(feedVersion: version) }
        return url
    }
}

/// Live data for previews and tests, in step with `PreviewTimetable`: every
/// trip runs `delaySeconds` late.
public struct PreviewLive: LiveQuerying {
    /// How late every trip runs. Negative is early.
    public var delaySeconds: Int
    /// Must match the timetable's, so live arrivals line up.
    public var rideMinutes: Int
    public var alertList: [LiveAlert]
    /// When set, every call throws this error.
    public var failure: LiveError?
    public var now: @Sendable () -> Date

    public static let sampleAlert = LiveAlert(
        id: "preview-1",
        header: "Lift out of service at Midway Station",
        description: "The lift to platform 2 is being repaired. Use the ramp from Station Road.",
        cause: "maintenance", effect: "accessibility_issue",
        routeIDs: [PreviewTimetable.trainRoute.id], stopIDs: [PreviewTimetable.midway.id])

    public init(
        delaySeconds: Int = 120, rideMinutes: Int = 20, alertList: [LiveAlert] = [sampleAlert], failure: LiveError? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.delaySeconds = delaySeconds
        self.rideMinutes = rideMinutes
        self.alertList = alertList
        self.failure = failure
        self.now = now
    }

    private func check() throws {
        if let failure { throw failure }
    }

    /// A preview trip id is its departure time in minutes since 1970.
    private func liveStart(of tripID: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(tripID * 60 + delaySeconds))
    }

    public func predictions(feedVersion: Int, tripIDs: [Int]) async throws -> LivePredictions {
        try check()
        // The preview's places in the order `PreviewTimetable.calls` lists
        // them, then back again, so a ride in either direction finds its
        // boarding stop before its alighting stop.
        let outward = [PreviewTimetable.city, PreviewTimetable.midway, PreviewTimetable.hilltop, PreviewTimetable.kingStreet, PreviewTimetable.interchange]
            .map(\.id)
        let stops = outward + outward.reversed()
        let trips = Dictionary(
            uniqueKeysWithValues: Set(tripIDs).map { tripID in
                let start = liveStart(of: tripID)
                // Every place gets the trip's live departure and arrival, so any
                // pair of them reads as "this ride, running late".
                let times = stops.enumerated().map { index, stopID in
                    LiveStopTime(sequence: index + 1, stopID: stopID, arrival: start.addingTimeInterval(TimeInterval(rideMinutes * 60)), departure: start)
                }
                return (tripID, times)
            })
        return LivePredictions(asOf: now(), trips: trips)
    }

    public func vehicles(feedVersion: Int, tripIDs: [Int], routeIDs: [String]) async throws -> LiveVehicles {
        try check()
        // One vehicle per trip, halfway along the preview's train line.
        let position = PreviewTimetable.positions[PreviewTimetable.midway.id] ?? Coordinate(latitude: 0, longitude: 0)
        let vehicles = Set(tripIDs).sorted().map { tripID in
            LiveVehicle(tripID: tripID, coordinate: position, bearing: 160, status: .inTransit, at: now(), label: "Preview \(tripID % 1000)")
        }
        return LiveVehicles(asOf: now(), vehicles: vehicles)
    }

    public func alerts(routeIDs: [String], stopIDs: [Int], tripIDs: [Int]) async throws -> LiveAlerts {
        try check()
        let matching = alertList.filter { alert in
            alert.isNetworkWide || !Set(alert.routeIDs).isDisjoint(with: routeIDs) || !Set(alert.stopIDs).isDisjoint(with: stopIDs)
                || !Set(alert.tripIDs).isDisjoint(with: tripIDs)
        }
        return LiveAlerts(asOf: now(), alerts: matching)
    }
}

extension AppServices {
    /// Services backed by fakes, with saved trips in a throwaway file.
    /// - Parameters:
    ///   - timetable: Pass `nil` to preview the first-run state.
    ///   - live: Pass `nil` to preview the app without a backend.
    public static func preview(
        timetable: (any TimetableQuerying)? = PreviewTimetable(),
        updater: any BundleUpdating = PreviewUpdater(),
        live: (any LiveQuerying)? = PreviewLive()
    ) -> AppServices {
        let file = FileManager.default.temporaryDirectory.appending(path: "torrens-preview-\(UUID().uuidString).json")
        return AppServices(timetable: timetable, savedTrips: SavedTripStore(fileURL: file), updater: updater, live: live, open: { _ in PreviewTimetable() })
    }
}
