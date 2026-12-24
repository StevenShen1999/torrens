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

    /// What the board says when it has nothing to list.
    enum EmptyReason: Equatable {
        /// The trip is limited to routes that no longer run between its stops.
        case savedRoutesGone
        /// The trip is limited to routes, so it lists direct services only.
        case noDirectServices
        case noJourneys
    }

    /// How many journeys are asked for at first, and per "show later". A
    /// journey search costs far more than looking up direct services.
    static let pageSize = 10
    /// With live times, journeys timetabled to have left within this long
    /// are looked up too: one of them running late can still be caught.
    static let lookBack: TimeInterval = 20 * 60
    /// The most journeys looked up from before now. Few, because the search
    /// goes on past now until it has this many.
    static let lookBackLimit = 8

    private(set) var trip: SavedTrip
    /// The next journeys by the timetable, soonest first: direct services
    /// and, for a trip with no route filter, journeys with changes.
    private var upcoming: [Journey] = []
    /// Journeys the timetable says have just left. One is shown while live
    /// times say it has yet to leave.
    private var earlier: [Journey] = []
    private(set) var phase: Phase = .loading
    /// `true` while a further page of journeys is being found.
    private(set) var isShowingMore = false
    /// "All routes" or "Routes B1, B1X".
    private(set) var routeSummary: String
    /// `true` when the trip is limited to routes and none of them runs between
    /// its stops in this timetable, for example after a route was renumbered.
    private(set) var savedRoutesAreGone = false
    /// Set when reversing the trip could not be saved.
    var errorMessage: String?

    /// Live times for the rides on screen. Without a backend it has none.
    let liveTimes: LiveTimesModel
    /// How many service alerts apply now to the routes on screen.
    let alerts: AlertCountModel

    private var timetable: any TimetableQuerying
    private let store: SavedTripStore
    private let now: @Sendable () -> Date
    private let hasLive: Bool
    private var limit = BoardModel.pageSize
    private var loadCount = 0
    private var isRefreshing = false
    private var routeNamesLoaded = false

    /// - Parameters:
    ///   - live: `nil` without a backend: the board is the timetable alone.
    ///   - pause: The wait between two requests for live data. Tests pass
    ///     their own, so they do not sleep.
    init(
        trip: SavedTrip,
        timetable: any TimetableQuerying,
        store: SavedTripStore,
        live: (any LiveQuerying)? = nil,
        now: @escaping @Sendable () -> Date,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.trip = trip
        self.timetable = timetable
        self.store = store
        self.now = now
        hasLive = live != nil
        liveTimes = LiveTimesModel(timetable: timetable, live: live, now: now, pause: pause)
        alerts = AlertCountModel(live: live, now: now, pause: pause)
        routeSummary = TripText.routeSummary(filter: trip.routeFilter, routes: [])
    }

    /// The journeys to show, soonest first: the ones still to leave, and
    /// before them any that should have left but is running late. One whose
    /// vehicle has gone is left out, also when it went early.
    var journeys: [Journey] {
        let current = now()
        return (earlier + upcoming).filter { !hasGone($0, at: current) }
    }

    /// `true` when the timetable may hold journeys after the last one shown.
    var canShowMore: Bool { phase == .loaded && !upcoming.isEmpty && upcoming.count >= limit }

    /// Every ride live times are looked up for, in order: the rides of the
    /// journeys on screen, and of the ones that may be running late.
    var rides: [Departure] { (earlier + upcoming).flatMap(\.rides) }

    /// Why the loaded board is empty.
    var emptyReason: EmptyReason {
        if savedRoutesAreGone { return .savedRoutesGone }
        return trip.routeFilter == nil ? .noJourneys : .noDirectServices
    }

    /// What live times change about a journey on the board. Empty when
    /// there are none, and the journey then reads as the timetable has it.
    func live(for journey: Journey) -> JourneyLive {
        JourneyLive(journey) { liveTimes.times(for: $0) }
    }

    /// Hands what is on screen to the live models: the rides for live times,
    /// their routes for the alert count. Each asks again when its part
    /// changed. Call it when `rides` changes; the board never waits for it.
    func showLive() async {
        let rides = rides
        async let times: Void = liveTimes.show(rides: rides)
        async let count: Void = alerts.show(routeIDs: rides.map(\.route.id))
        _ = await (times, count)
    }

    private func hasGone(_ journey: Journey, at date: Date) -> Bool {
        live(for: journey).hasGone(journey, at: date)
    }

    /// Fetches the next journeys from now. Keeps showing the current list
    /// while it works. A trip with a route filter gets direct services on
    /// those routes only, as `JourneyOptions.routes` promises.
    ///
    /// With live times it also fetches the journeys that should just have
    /// left, so that one running late shows until its live departure has
    /// passed, though the timetable no longer lists it: also on a board
    /// opened after its timetabled time, and after live times were away for
    /// a while. The order and the paging go by timetabled times.
    func load() async {
        loadCount += 1
        let token = loadCount
        let trip = trip
        let after = now()
        let options = JourneyOptions(routes: trip.routeFilter)
        do {
            let next = try await timetable.journeys(from: trip.origin, to: trip.destination, options: options, after: after, limit: limit)
            var before: [Journey] = []
            if hasLive {
                let recent = try await timetable.journeys(
                    from: trip.origin, to: trip.destination, options: options, after: after.addingTimeInterval(-Self.lookBack),
                    limit: Self.lookBackLimit)
                let listed = Set(next.map(\.id))
                before = recent.filter { $0.departure < after && !listed.contains($0.id) }
            }
            // The trip was reversed or a newer load started; let that one win.
            guard token == loadCount else { return }
            upcoming = next
            earlier = before
            phase = .loaded
        } catch {
            guard token == loadCount else { return }
            upcoming = []
            earlier = []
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

    /// Call on every clock tick. Once the timetabled time of a listed
    /// journey has passed, fetches the list again: the journey then counts
    /// as one that should have left, and shows only while it runs late.
    func refreshIfFirstDeparted() async {
        let current = now()
        guard phase == .loaded, !isRefreshing, upcoming.contains(where: { $0.departure < current }) else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await load()
    }

    /// Asks for another page of later journeys. `isShowingMore` is `true`
    /// while they are being found, which takes a moment for journeys with
    /// changes.
    func showMore() async {
        guard canShowMore, !isShowingMore else { return }
        isShowingMore = true
        defer { isShowingMore = false }
        limit += Self.pageSize
        await load()
    }

    /// Swaps origin and destination in place, in the saved trips too.
    /// - Parameter saved: Called with the reversed trip once it is saved,
    ///   before its journeys are looked up.
    func reverse(saved: (SavedTrip) -> Void = { _ in }) async {
        var reversed = trip.reversed()
        // The trips list may have moved the trip to another collection
        // since the board opened: saving replaces the whole trip.
        if let current = await store.all().first(where: { $0.id == trip.id }) {
            reversed.collection = current.collection
        }
        do {
            try await store.update(reversed)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        trip = reversed
        saved(reversed)
        routeSummary = TripText.routeSummary(filter: reversed.routeFilter, routes: [])
        routeNamesLoaded = false
        savedRoutesAreGone = false
        upcoming = []
        earlier = []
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
        // Live times belong to the old timetable's trips: none until the new
        // list is in.
        liveTimes.use(timetable: timetable)
        await load()
        await showLive()
    }
}

/// The journeys grouped under day headers, each with its position in the
/// whole list.
struct BoardSection: Identifiable, Equatable {
    struct Row: Identifiable, Equatable {
        var index: Int
        var journey: Journey
        var id: String { journey.id }
    }

    /// The Adelaide calendar day these journeys set off on, as `yyyymmdd`.
    var id: Int
    /// `nil` for today.
    var header: String?
    var rows: [Row]

    /// Splits `journeys` (soonest first) by the Adelaide calendar day each
    /// one sets off on.
    static func sections(for journeys: [Journey], now: Date, locale: Locale = .current) -> [BoardSection] {
        var sections: [BoardSection] = []
        for (index, journey) in journeys.enumerated() {
            let row = Row(index: index, journey: journey)
            let header = TimeText.dayHeader(for: journey.departure, now: now, locale: locale)
            // A journey that slipped into yesterday as midnight passed stays with today.
            let day = header == nil ? AdelaideCalendar.serviceDate(for: now).yyyymmdd : AdelaideCalendar.serviceDate(for: journey.departure).yyyymmdd
            if let last = sections.indices.last, sections[last].id == day {
                sections[last].rows.append(row)
            } else {
                sections.append(BoardSection(id: day, header: header, rows: [row]))
            }
        }
        return sections
    }
}
