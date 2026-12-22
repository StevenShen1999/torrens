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
    case service(Departure)
    case about
}

/// Everything after first run: the trips list and the screens it leads to.
struct HomeView: View {
    @State private var session: TimetableSession
    private let store: SavedTripStore
    private let now: @Sendable () -> Date

    init(services: AppServices, timetable: any TimetableQuerying, now: @escaping @Sendable () -> Date) {
        self.now = now
        store = services.savedTrips
        let session = TimetableSession(timetable: timetable, updater: services.updater) { url in
            try services.openTimetable(at: url)
            guard let opened = services.timetable else { throw TorrensError.corruptBundle("The timetable did not open.") }
            return opened
        }
        _session = State(initialValue: session)
    }

    var body: some View {
        NavigationStack {
            TripsListView(session: session, store: store, now: now)
                .navigationDestination(for: Destination.self) { destination in
                    switch destination {
                    case .board(let trip):
                        BoardView(trip: trip, session: session, store: store, now: now)
                    case .service(let departure):
                        ServiceDetailView(departure: departure, timetable: session.timetable)
                    case .about:
                        AboutView(session: session, now: now)
                    }
                }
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
