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

    func record(search text: String) {
        searches.append(text)
    }

    func record(_ request: DepartureRequest) {
        departureRequests.append(request)
    }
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
