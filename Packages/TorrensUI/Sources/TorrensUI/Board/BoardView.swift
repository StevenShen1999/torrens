import SwiftUI
import TorrensCore

/// The next departures for one saved trip.
struct BoardView: View {
    @State private var model: BoardModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let session: TimetableSession
    private let now: @Sendable () -> Date

    init(trip: SavedTrip, session: TimetableSession, store: SavedTripStore, now: @escaping @Sendable () -> Date) {
        self.session = session
        self.now = now
        _model = State(initialValue: BoardModel(trip: trip, timetable: session.timetable, store: store, now: now))
    }

    var body: some View {
        // Countdowns are whole minutes, but a departure can fall on any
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
        .refreshable { await model.load() }
        .task { await model.load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await model.load() }
            }
        }
        .onChange(of: session.revision) {
            Task { await model.use(timetable: session.timetable) }
        }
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
                if model.departures.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label(model.savedRoutesAreGone ? "Saved routes not found" : "No more direct services", systemImage: Symbol.noServices.rawValue)
                        } description: {
                            Text(
                                model.savedRoutesAreGone
                                    ? "The routes saved with this trip no longer run between these stops. Save the trip again to choose from the current routes."
                                    : "The timetable has nothing further for this trip.")
                        }
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("board.empty")
                    }
                } else {
                    departures(now: now)
                }
            }
        }
    }

    @ViewBuilder
    private func departures(now: Date) -> some View {
        ForEach(BoardSection.sections(for: model.departures, now: now)) { section in
            Section {
                ForEach(section.rows) { row in
                    NavigationLink(value: Destination.service(row.departure)) {
                        DepartureRow(departure: row.departure, now: now)
                    }
                    .accessibilityIdentifier("board.row.\(row.index)")
                }
            } header: {
                if let header = section.header {
                    Text(header)
                }
            }
        }
        if model.canShowMore {
            Section {
                Button("Show later services") {
                    Task { await model.showMore() }
                }
                .accessibilityIdentifier("board.more")
            }
        }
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
                Task { await model.reverse() }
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

/// One departure: when it leaves and arrives, what it is, where to board.
private struct DepartureRow: View {
    let departure: Departure
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Times and countdown side by side when they fit; stacked at
            // large text sizes.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    times
                    Spacer(minLength: 0)
                    countdown
                }
                VStack(alignment: .leading, spacing: 2) {
                    countdown
                    times
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    RouteBadge(route: departure.route)
                    Text(departure.headsign)
                        .lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    RouteBadge(route: departure.route)
                    Text(departure.headsign)
                }
            }
            if let boarding {
                Text(boarding)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ServiceNote(mode: departure.route.mode)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenSummary)
    }

    /// More than two hours out the countdown is a clock time, which repeats
    /// the departure time beside it, so it steps back.
    private var countdown: some View {
        let isSoon = departure.departure.timeIntervalSince(now) <= 2 * 3600
        return Text(TimeText.countdown(to: departure.departure, now: now))
            .font(.title3.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(isSoon ? .primary : .secondary)
    }

    private var times: some View {
        let leaves = Text(TimeText.clock(departure.departure)).fontWeight(.semibold)
        let arrives = Text(TimeText.clock(departure.arrival))
        return Text("\(leaves) \(Text("→ \(arrives)").foregroundStyle(.secondary))")
            .monospacedDigit()
    }

    private var boarding: String? {
        TripText.stopDescription(departure.boardStop).map { "Board at \($0)" }
    }

    private var spokenSummary: String {
        var parts = [
            "\(departure.route.mode.label) \(departure.route.badgeText) to \(departure.headsign)",
            "leaves \(TimeText.spokenCountdown(to: departure.departure, now: now)), \(TimeText.clock(departure.departure))",
            "arrives \(TimeText.clock(departure.arrival))",
        ]
        if let boarding { parts.append(boarding) }
        if let note = departure.route.mode.serviceNote { parts.append(note) }
        return parts.joined(separator: ", ")
    }
}
