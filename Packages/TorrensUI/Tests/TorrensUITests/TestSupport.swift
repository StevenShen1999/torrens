import Foundation
import TorrensCore

@testable import TorrensUI

/// A moment given as Adelaide wall-clock time.
func adelaide(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    AdelaideCalendar.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
}

/// Formatting in tests is pinned to Australian English ("5:42 pm").
let australia = Locale(identifier: "en_AU")

/// A clock the test moves by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date) {
        value = start
    }

    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { value += seconds }
    }

    /// The closure the view models take.
    var read: @Sendable () -> Date {
        { self.now }
    }
}

/// A saved-trip store in a throwaway file, optionally with trips in it.
func temporaryStore(_ trips: [SavedTrip] = []) async throws -> SavedTripStore {
    let file = FileManager.default.temporaryDirectory.appending(path: "torrens-ui-tests-\(UUID().uuidString).json")
    let store = SavedTripStore(fileURL: file)
    for trip in trips { try await store.add(trip) }
    return store
}

/// A store whose file can never be written, so every change fails.
func unwritableStore() -> SavedTripStore {
    SavedTripStore(fileURL: URL(fileURLWithPath: "/dev/null/torrens/saved-trips.json"))
}

struct DepartureRequest: Equatable {
    var routes: Set<String>?
    var after: Date
    var limit: Int
}

/// What a `FakeTimetable` was asked for.
actor CallLog {
    private(set) var searches: [String] = []
    private(set) var departureRequests: [DepartureRequest] = []
    private(set) var journeyRequests: [JourneyRequest] = []
    private(set) var lineRequests: [String] = []

    func record(search text: String) {
        searches.append(text)
    }

    func record(line routeID: String) {
        lineRequests.append(routeID)
    }

    func record(_ request: DepartureRequest) {
        departureRequests.append(request)
    }

    func record(_ request: JourneyRequest) {
        journeyRequests.append(request)
    }
}

struct JourneyRequest: Equatable {
    var options: JourneyOptions
    var after: Date
    var limit: Int
}

/// `PreviewTimetable` with the parts a test needs to control replaced, and a
/// record of what was asked.
struct FakeTimetable: TimetableQuerying {
    var base = PreviewTimetable()
    /// Returned for every pair of places when set.
    var routeList: [RouteInfo]?
    /// Overrides the last day the timetable covers.
    var validTo: ServiceDate?
    /// Served (filtered by time and route) instead of invented services.
    var departureList: [Departure]?
    /// Returned for every trip when set.
    var callList: [StopCall]?
    /// Served (filtered by time) instead of the preview's journeys.
    var journeyList: [Journey]?
    /// Returned for every leg when set.
    var pathPoints: [Coordinate]?
    /// Where stops are, when set: only these have a position.
    var stopPositions: [Int: Coordinate]?
    /// The line between two stop sequences of any trip, when set.
    var pathBetween: (@Sendable (_ from: Int, _ to: Int) -> [Coordinate])?
    /// Returned for every line search when set.
    var lineList: [RouteInfo]?
    /// Returned as the stops of every line when set.
    var lineStops: [LineDirection]?
    /// Holds journey searches back while it is closed.
    var journeyGate: SearchGate?
    let log = CallLog()

    func info() async throws -> TimetableInfo {
        var info = try await base.info()
        if let validTo { info.validTo = validTo }
        return info
    }

    func searchPlaces(matching text: String, limit: Int) async throws -> [Place] {
        await log.record(search: text)
        return try await base.searchPlaces(matching: text, limit: limit)
    }

    func searchRoutes(matching text: String, limit: Int) async throws -> [RouteInfo] {
        if let lineList { return Array(lineList.prefix(limit)) }
        return try await base.searchRoutes(matching: text, limit: limit)
    }

    func stops(onRoute routeID: String) async throws -> [LineDirection] {
        await log.record(line: routeID)
        if let lineStops { return lineStops }
        return try await base.stops(onRoute: routeID)
    }

    func place(id: Int) async throws -> Place? {
        try await base.place(id: id)
    }

    func destinations(from origin: Place) async throws -> [Place] {
        try await base.destinations(from: origin)
    }

    func routes(from origin: Place, to destination: Place) async throws -> [RouteInfo] {
        if let routeList { return routeList }
        return try await base.routes(from: origin, to: destination)
    }

    func departures(from origin: Place, to destination: Place, routes: Set<String>?, after: Date, limit: Int) async throws -> [Departure] {
        await log.record(DepartureRequest(routes: routes, after: after, limit: limit))
        guard let departureList else {
            return try await base.departures(from: origin, to: destination, routes: routes, after: after, limit: limit)
        }
        return Array(departureList.filter { $0.departure >= after && (routes?.contains($0.route.id) ?? true) }.prefix(limit))
    }

    func calls(tripID: Int, serviceDate: ServiceDate) async throws -> [StopCall] {
        if let callList { return callList }
        return try await base.calls(tripID: tripID, serviceDate: serviceDate)
    }

    func journeys(from origin: Place, to destination: Place, options: JourneyOptions, after: Date, limit: Int) async throws -> [Journey] {
        await log.record(JourneyRequest(options: options, after: after, limit: limit))
        await journeyGate?.pass()
        guard let journeyList else {
            return try await base.journeys(from: origin, to: destination, options: options, after: after, limit: limit)
        }
        return Array(journeyList.filter { $0.departure >= after }.prefix(limit))
    }

    func path(tripID: Int, serviceDate: ServiceDate, from boardSequence: Int, to alightSequence: Int) async throws -> [Coordinate] {
        if let pathBetween { return pathBetween(boardSequence, alightSequence) }
        if let pathPoints { return pathPoints }
        return try await base.path(tripID: tripID, serviceDate: serviceDate, from: boardSequence, to: alightSequence)
    }

    func coordinates(ofStops ids: [Int]) async throws -> [Int: Coordinate] {
        if let stopPositions { return stopPositions.filter { ids.contains($0.key) } }
        return try await base.coordinates(ofStops: ids)
    }
}

/// What a `FakeLive` was asked for.
actor LiveLog {
    private(set) var predictionRequests: [[Int]] = []
    private(set) var vehicleRequests: [AlertScope] = []
    private(set) var alertRequests: [AlertScope] = []

    func record(predictions tripIDs: [Int]) {
        predictionRequests.append(tripIDs)
    }

    func record(vehicles scope: AlertScope) {
        vehicleRequests.append(scope)
    }

    func record(alerts scope: AlertScope) {
        alertRequests.append(scope)
    }
}

/// Live data a test scripts, with a record of what was asked.
struct FakeLive: LiveQuerying {
    /// Stop times by trip id; trips not listed have no live data.
    var predictionsByTrip: [Int: [LiveStopTime]] = [:]
    var vehicleList: [LiveVehicle] = []
    /// Returned whatever is asked for.
    var alertList: [LiveAlert] = []
    var asOf = adelaide(2027, 1, 5, 10, 0)
    /// When set, every call throws this error.
    var failure: LiveError?
    let log = LiveLog()

    func predictions(feedVersion: Int, tripIDs: [Int]) async throws -> LivePredictions {
        await log.record(predictions: tripIDs)
        if let failure { throw failure }
        return LivePredictions(asOf: asOf, trips: predictionsByTrip.filter { tripIDs.contains($0.key) })
    }

    func vehicles(feedVersion: Int, tripIDs: [Int], routeIDs: [String]) async throws -> LiveVehicles {
        await log.record(vehicles: AlertScope(routeIDs: routeIDs, tripIDs: tripIDs))
        if let failure { throw failure }
        return LiveVehicles(asOf: asOf, vehicles: vehicleList)
    }

    func alerts(routeIDs: [String], stopIDs: [Int], tripIDs: [Int]) async throws -> LiveAlerts {
        await log.record(alerts: AlertScope(routeIDs: routeIDs, stopIDs: stopIDs, tripIDs: tripIDs))
        if let failure { throw failure }
        return LiveAlerts(asOf: asOf, alerts: alertList)
    }
}

/// Holds searches back until it is opened, so a test can look at a model
/// while it waits for its timetable.
actor SearchGate {
    private var isClosed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// How many searches are waiting.
    var waiting: Int { waiters.count }

    func close() { isClosed = true }

    func open() {
        isClosed = false
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func pass() async {
        guard isClosed else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// An updater that reports some progress and then waits to be told how the
/// download ends.
actor GatedUpdater: BundleUpdating {
    private var waiter: CheckedContinuation<Void, Never>?
    private var isReleased = false
    private let reported: [Double]

    init(reporting reported: [Double]) {
        self.reported = reported
    }

    func release() {
        isReleased = true
        waiter?.resume()
        waiter = nil
    }

    func installedBundle() async -> URL? { nil }

    func check() async throws -> UpdateStatus { .upToDate(feedVersion: 9001) }

    func install(progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        for value in reported { progress?(value) }
        if !isReleased {
            await withCheckedContinuation { waiter = $0 }
        }
        return URL(fileURLWithPath: "/dev/null")
    }
}

/// Waits for work that hops to the main actor (progress reports) to land.
@MainActor
func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// A departure of the preview train route at an Adelaide wall-clock time.
func departure(
    at time: Date,
    route: RouteInfo = PreviewTimetable.trainRoute,
    from origin: Place = PreviewTimetable.city,
    to destination: Place = PreviewTimetable.hilltop,
    rideMinutes: Int = 20
) -> Departure {
    Departure(
        tripID: Int(time.timeIntervalSince1970) / 60,
        serviceDate: AdelaideCalendar.serviceDate(for: time),
        route: route,
        headsign: destination.name,
        departure: time,
        arrival: time.addingTimeInterval(TimeInterval(rideMinutes * 60)),
        boardStop: StopRef(id: origin.id, name: origin.name, detail: origin.detail, code: origin.code),
        alightStop: StopRef(id: destination.id, name: destination.name, detail: destination.detail, code: destination.code)
    )
}
