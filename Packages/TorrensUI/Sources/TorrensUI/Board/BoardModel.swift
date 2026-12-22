import Foundation
import Observation
import TorrensCore

/// The departures board for one saved trip.
@MainActor
@Observable
final class BoardModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(message: String)
    }

    /// How many departures are asked for at first, and per "show later".
    static let pageSize = 40

    private(set) var trip: SavedTrip
    private(set) var departures: [Departure] = []
    private(set) var phase: Phase = .loading
    /// "All routes" or "Routes B1, B1X".
    private(set) var routeSummary: String
    /// `true` when the trip is limited to routes and none of them runs between
    /// its stops in this timetable, for example after a route was renumbered.
    private(set) var savedRoutesAreGone = false
    /// Set when reversing the trip could not be saved.
    var errorMessage: String?

    private var timetable: any TimetableQuerying
    private let store: SavedTripStore
    private let now: @Sendable () -> Date
    private var limit = BoardModel.pageSize
    private var loadCount = 0
    private var isRefreshing = false
    private var routeNamesLoaded = false

    init(trip: SavedTrip, timetable: any TimetableQuerying, store: SavedTripStore, now: @escaping @Sendable () -> Date) {
        self.trip = trip
        self.timetable = timetable
        self.store = store
        self.now = now
        routeSummary = TripText.routeSummary(filter: trip.routeFilter, routes: [])
    }

    /// `true` when the timetable may hold services after the last one shown.
    var canShowMore: Bool { phase == .loaded && !departures.isEmpty && departures.count >= limit }

    /// Fetches the next departures from now. Keeps showing the current list
    /// while it works.
    func load() async {
        loadCount += 1
        let token = loadCount
        let trip = trip
        do {
            let next = try await timetable.departures(from: trip.origin, to: trip.destination, routes: trip.routeFilter, after: now(), limit: limit)
            // The trip was reversed or a newer load started; let that one win.
            guard token == loadCount else { return }
            departures = next
            phase = .loaded
        } catch {
            guard token == loadCount else { return }
            departures = []
            phase = .failed(message: error.localizedDescription)
        }
        await loadRouteNames(for: trip)
    }

    /// Short names for the filtered routes, which are saved by id only.
    private func loadRouteNames(for trip: SavedTrip) async {
        guard let filter = trip.routeFilter, !routeNamesLoaded else { return }
        guard let routes = try? await timetable.routes(from: trip.origin, to: trip.destination), trip == self.trip else { return }
        routeNamesLoaded = true
        routeSummary = TripText.routeSummary(filter: filter, routes: routes)
        savedRoutesAreGone = filter.isDisjoint(with: routes.map(\.id))
    }

    /// Call on every clock tick. Once the first departure has gone, drops
    /// every departed service and fetches the list again.
    func refreshIfFirstDeparted() async {
        let current = now()
        guard phase == .loaded, !isRefreshing, let first = departures.first, first.departure < current else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        departures.removeAll { $0.departure < current }
        await load()
    }

    /// Asks for another page of later services.
    func showMore() async {
        guard canShowMore else { return }
        limit += Self.pageSize
        await load()
    }

    /// Swaps origin and destination in place, in the saved trips too.
    func reverse() async {
        let reversed = trip.reversed()
        do {
            try await store.update(reversed)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        trip = reversed
        routeSummary = TripText.routeSummary(filter: reversed.routeFilter, routes: [])
        routeNamesLoaded = false
        savedRoutesAreGone = false
        departures = []
        phase = .loading
        limit = Self.pageSize
        await load()
    }

    /// Switches to a newly installed timetable. Trip ids differ between
    /// timetables, so the list is fetched again.
    func use(timetable: any TimetableQuerying) async {
        self.timetable = timetable
        routeNamesLoaded = false
        savedRoutesAreGone = false
        await load()
    }
}

/// The departures grouped under day headers, each with its position in the
/// whole list.
struct BoardSection: Identifiable, Equatable {
    struct Row: Identifiable, Equatable {
        var index: Int
        var departure: Departure
        var id: String { departure.id }
    }

    /// The Adelaide calendar day of these departures, as `yyyymmdd`.
    var id: Int
    /// `nil` for today.
    var header: String?
    var rows: [Row]

    /// Splits `departures` (soonest first) by the Adelaide calendar day each
    /// one leaves on.
    static func sections(for departures: [Departure], now: Date, locale: Locale = .current) -> [BoardSection] {
        var sections: [BoardSection] = []
        for (index, departure) in departures.enumerated() {
            let row = Row(index: index, departure: departure)
            let header = TimeText.dayHeader(for: departure.departure, now: now, locale: locale)
            // A departure that slipped into yesterday as midnight passed stays with today.
            let day = header == nil ? AdelaideCalendar.serviceDate(for: now).yyyymmdd : AdelaideCalendar.serviceDate(for: departure.departure).yyyymmdd
            if let last = sections.indices.last, sections[last].id == day {
                sections[last].rows.append(row)
            } else {
                sections.append(BoardSection(id: day, header: header, rows: [row]))
            }
        }
        return sections
    }
}
