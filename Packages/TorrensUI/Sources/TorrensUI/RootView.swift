import SwiftUI
import TorrensCore

/// The app's root screen. Reads `AppServices` from the environment: shows the
/// first-run download until a timetable is installed, then the saved trips.
public struct RootView: View {
    @Environment(AppServices.self) private var services
    @State private var isBootstrapped = false
    private let now: @Sendable () -> Date

    /// - Parameter now: The clock every screen reads. The app passes a
    ///   shifted one in UI tests, where the fixture timetable's dates are fixed.
    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public var body: some View {
        Group {
            if !isBootstrapped {
                // Opening the installed timetable takes a moment; stay blank
                // like the launch screen rather than flash the first-run page.
                Color(.systemBackground)
                    .ignoresSafeArea()
            } else if let timetable = services.timetable {
                HomeView(services: services, timetable: timetable, now: now)
            } else {
                FirstRunView(services: services)
            }
        }
        .task {
            guard !isBootstrapped else { return }
            await services.bootstrap()
            isBootstrapped = true
        }
    }
}

/// The screens the navigation stack can push.
enum Destination: Hashable {
    case board(SavedTrip)
    /// One journey, leg by leg.
    case journey(Journey)
    /// Every stop of one service.
    case service(Departure)
    /// A journey drawn on the map. For one service, pass `Journey(direct:)`.
    case map(Journey)
    case alerts(AlertScope)
    case about
}

extension Destination {
    /// How long after its timetabled arrival a journey may still be on its
    /// way. The screens have live times only while the feed lists the trip,
    /// so this allows for a very late vehicle.
    static let finishedAfter: TimeInterval = 30 * 60

    /// When what the screen shows is over, by the timetable. `nil` for a
    /// screen that is not about one journey.
    private var ends: Date? {
        switch self {
        case .journey(let journey), .map(let journey): journey.arrival
        case .service(let departure): departure.arrival
        case .board, .alerts, .about: nil
        }
    }

    /// Whether the screen shows a journey that ended long enough ago that
    /// nothing on it can still be happening.
    func isFinished(at date: Date) -> Bool {
        guard let ends else { return false }
        return date.timeIntervalSince(ends) > Self.finishedAfter
    }

    /// `path` up to its first finished screen. That screen goes, and so do
    /// the ones opened from it.
    static func current(_ path: [Destination], at date: Date) -> [Destination] {
        Array(path.prefix { !$0.isFinished(at: date) })
    }
}

/// What a list of service alerts is about.
struct AlertScope: Hashable {
    /// GTFS route ids.
    var routeIDs: [String] = []
    var stopIDs: [Int] = []
    var tripIDs: [Int] = []

    /// The routes, trips and stops a journey uses.
    init(journey: Journey) {
        routeIDs = Array(Set(journey.rides.map(\.route.id))).sorted()
        tripIDs = journey.rides.map(\.tripID)
        stopIDs = Array(Set(journey.rides.flatMap { [$0.boardStop.id, $0.alightStop.id] })).sorted()
    }

    init(routeIDs: [String] = [], stopIDs: [Int] = [], tripIDs: [Int] = []) {
        self.routeIDs = routeIDs
        self.stopIDs = stopIDs
        self.tripIDs = tripIDs
    }
}

/// Everything after first run: the trips list and the screens it leads to.
struct HomeView: View {
    @State private var session: TimetableSession
    @State private var path: [Destination] = []
    @State private var absence = Absence()
    @Environment(\.scenePhase) private var scenePhase
    private let store: SavedTripStore
    /// `nil` when no backend is set: screens then hide their live parts.
    private let live: (any LiveQuerying)?
    private let now: @Sendable () -> Date

    init(services: AppServices, timetable: any TimetableQuerying, now: @escaping @Sendable () -> Date) {
        self.now = now
        store = services.savedTrips
        live = services.live
        let session = TimetableSession(timetable: timetable, updater: services.updater, now: now) { url in
            try services.openTimetable(at: url)
            guard let opened = services.timetable else { throw TorrensError.corruptBundle("The timetable did not open.") }
            return opened
        }
        _session = State(initialValue: session)
    }

    var body: some View {
        NavigationStack(path: $path) {
            TripsListView(session: session, store: store, now: now)
                .navigationDestination(for: Destination.self) { destination in
                    switch destination {
                    case .board(let trip):
                        BoardView(trip: trip, session: session, store: store, live: live, now: now)
                    case .journey(let journey):
                        JourneyDetailView(journey: journey, session: session, live: live, now: now)
                    case .service(let departure):
                        ServiceDetailView(departure: departure, session: session, live: live, now: now)
                    case .map(let journey):
                        JourneyMapView(journey: journey, session: session, live: live, now: now)
                    case .alerts(let scope):
                        AlertsView(scope: scope, live: live, now: now)
                    case .about:
                        AboutView(session: session, now: now)
                    }
                }
        }
        .task { await openRequestedScreen() }
        .onChange(of: scenePhase) { _, phase in
            if absence.endsLong(with: phase, at: now()) { comeBack() }
        }
        .onChange(of: session.revision) {
            // A journey, a service and a map are made of the replaced
            // timetable's trip ids, which mean something else in the new
            // one. Back to the board, which loads its journeys again.
            path.removeAll { destination in
                switch destination {
                case .journey, .service, .map: true
                case .board, .alerts, .about: false
                }
            }
        }
    }

    /// The app is active again after a long time in the background. Each
    /// screen asks for its own data again whenever the app becomes active;
    /// this is what only a long absence calls for.
    private func comeBack() {
        // A journey that ended a while ago has nothing left to show. Back to
        // the screen under it, usually the board, which lists what runs now.
        let current = Destination.current(path, at: now())
        if current.count != path.count { path = current }
        // An app left open for days would otherwise never hear of a new
        // timetable. The session decides whether it is time to ask.
        Task { await session.checkQuietly() }
    }

    /// For development and UI tests: with `TORRENS_OPEN` set to `journey`,
    /// `map` or `alerts`, the app starts on that screen, showing a journey
    /// from King St to City Station. Those places exist in the preview
    /// timetable (`TORRENS_PREVIEW=1`) and the mini bundle; with any other
    /// timetable nothing is found and nothing opens.
    private func openRequestedScreen() async {
        guard path.isEmpty, let screen = ProcessInfo.processInfo.environment["TORRENS_OPEN"] else { return }
        let found = try? await session.timetable.journeys(
            from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, options: JourneyOptions(), after: now(), limit: 1)
        guard let journey = found?.first else { return }
        switch screen {
        case "journey": path = [.journey(journey)]
        case "map": path = [.map(journey)]
        case "alerts": path = [.alerts(AlertScope(journey: journey))]
        default: break
        }
    }
}

#Preview("Trips") {
    RootView()
        .environment(AppServices.preview())
}

#Preview("First run") {
    RootView()
        .environment(AppServices.preview(timetable: nil))
}
