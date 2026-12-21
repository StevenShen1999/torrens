import Foundation

/// A small in-memory timetable for SwiftUI previews and view-model tests.
/// It mirrors the places of the mini fixture feed and invents a service every
/// 15 minutes, so results are predictable from the `after` date alone.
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
        return [route(for: origin)]
    }

    public func departures(from origin: Place, to destination: Place, routes: Set<String>?, after: Date, limit: Int) async throws -> [Departure] {
        try check()
        let route = route(for: origin)
        if let routes, !routes.contains(route.id) { return [] }
        let headway = TimeInterval(headwayMinutes * 60)
        let first = (after.timeIntervalSince1970 / headway).rounded(.up) * headway
        return (0..<limit).map { index in
            let departure = Date(timeIntervalSince1970: first + Double(index) * headway)
            return Departure(
                tripID: Int(departure.timeIntervalSince1970) / 60,
                serviceDate: AdelaideCalendar.serviceDate(for: departure),
                route: route,
                headsign: destination.name,
                departure: departure,
                arrival: departure.addingTimeInterval(TimeInterval(rideMinutes * 60)),
                boardStop: StopRef(id: origin.id, name: origin.name, detail: origin.detail, code: origin.code),
                alightStop: StopRef(id: destination.id, name: destination.name, detail: destination.detail, code: destination.code)
            )
        }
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

extension AppServices {
    /// Services backed by fakes, with saved trips in a throwaway file.
    /// - Parameter timetable: Pass `nil` to preview the first-run state.
    public static func preview(
        timetable: (any TimetableQuerying)? = PreviewTimetable(),
        updater: any BundleUpdating = PreviewUpdater()
    ) -> AppServices {
        let file = FileManager.default.temporaryDirectory.appending(path: "torrens-preview-\(UUID().uuidString).json")
        return AppServices(timetable: timetable, savedTrips: SavedTripStore(fileURL: file), updater: updater, open: { _ in PreviewTimetable() })
    }
}
