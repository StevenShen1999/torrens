import SwiftUI
import TorrensCore

/// The next journeys for one saved trip: direct services and, when the trip
/// has no route filter, journeys with changes.
struct BoardView: View {
    @State private var model: BoardModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let session: TimetableSession
    private let now: @Sendable () -> Date
    private let tripChanged: (SavedTrip) -> Void

    /// - Parameters:
    ///   - live: Live data, or `nil` without a backend: the board then
    ///     shows the timetable alone.
    ///   - tripChanged: Called with the saved trip as it now is, once the
    ///     board has changed it and the change is saved. For a trips list
    ///     that is on screen beside the board.
    init(
        trip: SavedTrip, session: TimetableSession, store: SavedTripStore, live: (any LiveQuerying)?, now: @escaping @Sendable () -> Date,
        tripChanged: @escaping (SavedTrip) -> Void = { _ in }
    ) {
        self.session = session
        self.now = now
        self.tripChanged = tripChanged
        _model = State(initialValue: BoardModel(trip: trip, timetable: session.timetable, store: store, live: live, now: now))
    }

    /// Live data is asked for only while the board is on screen and the app
    /// is active: its tasks are cancelled when either stops being true, and
    /// start again when the live model may ask again after a new timetable.
    private struct LivePace: Equatable {
        var isActive: Bool
        var generation: Int
    }

    private var livePace: LivePace {
        LivePace(isActive: scenePhase == .active, generation: model.liveTimes.generation)
    }

    var body: some View {
        // Countdowns are whole minutes, but a journey can start on any
        // second, so the board looks at the clock every second. The timeline
        // only sets the pace: the time comes from the same clock as the query.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            list(now: now())
                .onChange(of: context.date) {
                    Task { await model.refreshIfFirstDeparted() }
                }
        }
        .navigationTitle("Departures")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await model.load()
            // The timetable is what the pull waits for; live data follows.
            Task {
                async let times: Void = model.liveTimes.ask()
                async let alerts: Void = model.alerts.ask()
                _ = await (times, alerts)
            }
        }
        .task { await model.load() }
        .task(id: livePace) {
            guard scenePhase == .active else { return }
            await model.liveTimes.poll()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.alerts.poll()
        }
        .onChange(of: model.rides) {
            Task { await model.showLive() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await model.load() }
            }
        }
        .onChange(of: session.revision) {
            Task { await model.use(timetable: session.timetable) }
        }
        .catchingUp(session, when: model.liveTimes.needsNewTimetable)
        .alert("Couldn't reverse this trip", isPresented: hasError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var hasError: Binding<Bool> {
        Binding {
            model.errorMessage != nil
        } set: { isShown in
            if !isShown { model.errorMessage = nil }
        }
    }

    private func list(now: Date) -> some View {
        List {
            Section {
                header
                if model.alerts.hasAny {
                    alertsLink
                }
                if model.liveTimes.needsNewTimetable {
                    LiveNoteLink()
                        .accessibilityIdentifier("board.liveNote")
                }
            }
            switch model.phase {
            case .loading:
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            case .failed(let message):
                Section {
                    ContentUnavailableView {
                        Label("Couldn't load departures", systemImage: Symbol.warning.rawValue)
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try again") {
                            Task { await model.load() }
                        }
                    }
                    .listRowBackground(Color.clear)
                }
            case .loaded:
                if model.journeys.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label(emptyTitle, systemImage: Symbol.noServices.rawValue)
                        } description: {
                            Text(emptyMessage)
                        }
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("board.empty")
                    }
                } else {
                    journeys(now: now)
                }
            }
        }
    }

    private var emptyTitle: String {
        switch model.emptyReason {
        case .savedRoutesGone: "Saved routes not found"
        case .noDirectServices: "No more direct services"
        case .noJourneys: "No more journeys"
        }
    }

    private var emptyMessage: String {
        switch model.emptyReason {
        case .savedRoutesGone:
            "The routes saved with this trip no longer run between these stops. Save the trip again to choose from the current routes."
        case .noDirectServices, .noJourneys:
            "The timetable has nothing further for this trip."
        }
    }

    @ViewBuilder
    private func journeys(now: Date) -> some View {
        ForEach(BoardSection.sections(for: model.journeys, now: now)) { section in
            Section {
                ForEach(section.rows) { row in
                    NavigationLink(value: Destination.journey(row.journey)) {
                        JourneyRow(journey: row.journey, now: now, live: model.live(for: row.journey), index: row.index)
                    }
                    .accessibilityIdentifier("board.row.\(row.index)")
                }
            } header: {
                if let header = section.header {
                    Text(header)
                }
            }
        }
        if model.canShowMore || model.isShowingMore {
            Section {
                // The end of the list fetches the next journeys by coming
                // on screen. A page is ten rows, more than a screen, so the
                // new rows push this one out of view and it is not asked
                // again until the user scrolls down to it.
                HStack(spacing: 8) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text("Finding later journeys…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("board.more")
                .onAppear {
                    Task { await model.showMore() }
                }
            }
        }
    }

    /// The count of alerts for the routes on screen: the ones that apply
    /// now, in orange, or the ones still to come. Opens the alerts for
    /// those routes.
    private var alertsLink: some View {
        let count = model.alerts.count
        let upcoming = model.alerts.upcoming
        return NavigationLink(value: Destination.alerts(model.alerts.scope)) {
            // Not a Label: inside a list row a Label gets the list's wide
            // icon column and pulls the row separator in with it.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(.alert)
                    .foregroundStyle(count > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
                Text(Self.alertsText(active: count, upcoming: upcoming))
            }
        }
        .accessibilityIdentifier("board.alerts")
    }

    /// "2 service alerts", "1 upcoming service alert", or both: "2 service
    /// alerts · 1 upcoming".
    static func alertsText(active: Int, upcoming: Int) -> String {
        if active == 0 {
            return upcoming == 1 ? "1 upcoming service alert" : "\(upcoming) upcoming service alerts"
        }
        let now = active == 1 ? "1 service alert" : "\(active) service alerts"
        return upcoming == 0 ? now : "\(now) · \(upcoming) upcoming"
    }

    private var header: some View {
        AdaptiveStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.trip.origin.name)
                    .font(.title3.weight(.semibold))
                Text("\(Text("to").foregroundStyle(.secondary)) \(Text(model.trip.destination.name).fontWeight(.semibold))")
                    .font(.title3)
                Text(model.routeSummary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(model.trip.origin.name) to \(model.trip.destination.name)")
            .accessibilityValue(model.routeSummary)
            .accessibilityAddTraits(.isHeader)
            Button {
                Task { await model.reverse(saved: tripChanged) }
            } label: {
                // At accessibility sizes the button sits under the names,
                // where there is room to say what it does.
                if dynamicTypeSize.isAccessibilitySize {
                    Label("Reverse", systemImage: Symbol.reverse.rawValue)
                } else {
                    Image(.reverse)
                        .fontWeight(.semibold)
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(dynamicTypeSize.isAccessibilitySize ? .capsule : .circle)
            .accessibilityLabel("Reverse trip")
            .accessibilityIdentifier("board.reverse")
        }
        .padding(.vertical, 2)
    }
}
