import SwiftUI
import TorrensCore

/// One journey, leg by leg, with the waits and walks between rides.
struct JourneyDetailView: View {
    @State private var model: JourneyDetailModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    private let session: TimetableSession
    private let now: @Sendable () -> Date

    /// `RootView` creates the screen with exactly these arguments. The
    /// journey came from the session's timetable as it is now, and live
    /// times are asked for with that timetable's feed version.
    /// - Parameter live: Live data, or `nil` without a backend: the screen
    ///   then shows the timetable alone.
    init(journey: Journey, session: TimetableSession, live: (any LiveQuerying)?, now: @escaping @Sendable () -> Date) {
        self.session = session
        self.now = now
        let liveTimes = LiveTimesModel(rides: journey.rides, timetable: session.timetable, live: live, now: now)
        _model = State(initialValue: JourneyDetailModel(journey: journey, liveTimes: liveTimes))
    }

    var body: some View {
        List {
            Section {
                // Only the header counts down, so only it follows the clock.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    JourneyHeader(model: model, now: now())
                }
                if model.needsNewTimetable {
                    LiveNoteLink()
                        .accessibilityIdentifier("journey.liveNote")
                }
            }
            ForEach(model.groups, id: \.first?.id) { group in
                Section {
                    ForEach(group) { part in
                        row(for: part)
                    }
                }
            }
        }
        .navigationTitle("Journey")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: Destination.map(model.journey)) {
                    Label("Map", systemImage: Symbol.map.rawValue)
                }
                .accessibilityIdentifier("journey.map")
            }
        }
        // Live times are asked for only while the screen is visible and the
        // app is active: the task is cancelled when either stops being true.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.liveTimes?.poll()
        }
        .onChange(of: session.revision) {
            // The journey is from the timetable that was just replaced: its
            // trip ids mean nothing to the new one.
            model.liveTimes?.retire()
        }
        .catchingUp(session, when: model.needsNewTimetable)
    }

    @ViewBuilder
    private func row(for part: JourneyPart) -> some View {
        switch part.kind {
        case .ride(let ride):
            let live = model.liveTimes(for: ride)
            RideLegRow(ride: ride, seconds: part.seconds, live: live, legIndex: part.legIndex, lineColor: lineColor(for: ride.route))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(part.spoken(live: live))
                .accessibilityIdentifier("journey.leg.\(part.legIndex)")
            NavigationLink(value: Destination.service(ride)) {
                BetweenRow(symbol: .stops, title: "All stops", detail: nil)
            }
            // Every ride has this link, so it says which ride it belongs to.
            .accessibilityLabel("All stops of \(ride.route.mode.label) \(ride.route.badgeText)")
            .accessibilityIdentifier("journey.stops.\(part.legIndex)")
        case .walk(let walk):
            let isAtRisk = model.partsAtRisk.contains(part.id)
            BetweenRow(
                symbol: .walk,
                title: "Walk \(TripText.distance(metres: walk.metres)) · \(TimeText.duration(part.seconds, rounding: .up))",
                detail: "\(walk.from.name) to \(walk.to.name)",
                isAtRisk: isAtRisk
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(part.spoken(isAtRisk: isAtRisk))
            .accessibilityIdentifier("journey.leg.\(part.legIndex)")
        case .wait(let wait):
            let isAtRisk = model.partsAtRisk.contains(part.id)
            BetweenRow(symbol: wait.isChange ? .change : .wait, title: wait.title, detail: wait.detail, isAtRisk: isAtRisk)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(part.spoken(isAtRisk: isAtRisk))
                .accessibilityIdentifier("journey.wait.\(part.legIndex)")
        }
    }

    /// The route's own colour for the line between its two stops, where it shows.
    private func lineColor(for route: RouteInfo) -> Color {
        RouteColors.line(colorHex: route.colorHex, onDarkBackground: colorScheme == .dark).map { Color($0) } ?? .primary
    }
}

/// From, to, when, how long and how many changes.
private struct JourneyHeader: View {
    let model: JourneyDetailModel
    let now: Date

    var body: some View {
        let journey = model.journey
        let live = model.live
        let departure = live.departure(of: journey)
        let arrival = live.arrival(of: journey)
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.originName)
                    .font(.title3.weight(.semibold))
                Text("\(Text("to").foregroundStyle(.secondary)) \(Text(model.destinationName).fontWeight(.semibold))")
                    .font(.title3)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    JourneyTimes(departure: departure, arrival: arrival)
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 2) {
                        countdown(to: departure)
                        JourneyTotal(departure: departure, arrival: arrival)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    countdown(to: departure)
                    JourneyTimes(departure: departure, arrival: arrival)
                    JourneyTotal(departure: departure, arrival: arrival)
                }
            }
            if let line = live.line {
                LiveLine(text: line, isLate: live.isLate)
            }
            if live.isAtRisk {
                ConnectionRiskNote()
            }
            Text(model.summary.changesText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            JourneyStrip(steps: model.summary.steps)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.spokenHeader(now: now))
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func countdown(to departure: Date) -> some View {
        if model.showsCountdown(at: now) {
            JourneyCountdown(departure: departure, now: now)
        }
    }
}

/// One ride: what to catch, then where and when you board and get off, joined
/// by a line in the route's colour. Live times take the timetable's place
/// where there are any, under a line that says so.
private struct RideLegRow: View {
    let ride: Departure
    let seconds: TimeInterval
    let live: LiveRideTimes?
    let legIndex: Int
    let lineColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    RouteBadge(route: ride.route)
                    Text(ride.headsign)
                        .font(.headline)
                        .lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    RouteBadge(route: ride.route)
                    Text(ride.headsign)
                        .font(.headline)
                }
            }
            Text("\(ride.route.mode.label) · \(TimeText.duration(shownSeconds, rounding: .up))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ServiceNote(mode: ride.route.mode)
            if let live, let line = live.line {
                LiveLine(text: line, isLate: live.isLate)
                    .accessibilityIdentifier("journey.live.\(legIndex)")
            }
            VStack(spacing: 0) {
                RideStopRow(stop: ride.boardStop, time: live?.departure?.time ?? ride.departure, isFirst: true, lineColor: lineColor)
                RideStopRow(stop: ride.alightStop, time: live?.arrival?.time ?? ride.arrival, isFirst: false, lineColor: lineColor)
            }
        }
        .padding(.vertical, 2)
    }

    /// How long the ride takes by the two times shown under it: live ones
    /// where there are any. The timetable's length when they do not make sense.
    private var shownSeconds: TimeInterval {
        let leaves = live?.departure?.time ?? ride.departure
        let arrives = live?.arrival?.time ?? ride.arrival
        let shown = TimeText.secondsShown(from: leaves, to: arrives)
        return shown > 0 ? shown : seconds
    }
}

/// Where a ride is boarded or left: a dot on the line, the stop, the time.
private struct RideStopRow: View {
    let stop: StopRef
    let time: Date
    /// The boarding stop, with the line running down from it; otherwise the
    /// stop you get off at, with the line running down to it.
    let isFirst: Bool
    let lineColor: Color

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            marker
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    name
                    clock
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            } else {
                name
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                clock
                    .padding(.vertical, 8)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The line runs the full height of the row, so the two rows join up.
    private var marker: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(lineColor)
                .frame(width: 4, height: 12)
                .opacity(isFirst ? 0 : 1)
            Circle()
                .fill(lineColor)
                .frame(width: 14, height: 14)
                .padding(.vertical, -2)
            Rectangle()
                .fill(lineColor)
                .frame(width: 4)
                .frame(maxHeight: .infinity)
                .opacity(isFirst ? 1 : 0)
        }
        // Decoration: it keeps its size so large text gets the width.
        .frame(width: BetweenRow.iconWidth)
        .accessibilityHidden(true)
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(stop.name)
                .fontWeight(.semibold)
            if let description = TripText.stopDescription(stop) {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var clock: some View {
        Text(TimeText.clock(time))
            .fontWeight(.semibold)
            .monospacedDigit()
    }
}

/// What lies between two rides, or leads on from one: a walk, a wait, the
/// link to a ride's stops. The icon sits in the column the ride's line runs in.
private struct BetweenRow: View {
    let symbol: Symbol
    let title: String
    let detail: String?
    /// Live times show that the change this row is part of may be missed.
    var isAtRisk = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static let iconWidth: CGFloat = 22

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            // At accessibility sizes the icon outgrows the column and takes
            // its own width.
            Image(symbol)
                .foregroundStyle(.secondary)
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : Self.iconWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if isAtRisk {
                    ConnectionRiskNote()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

#Preview("Bus, walk, train") {
    let bus = Departure(
        tripID: 1, serviceDate: ServiceDate(yyyymmdd: 20270105), route: PreviewTimetable.busRoute, headsign: PreviewTimetable.interchange.name,
        departure: Date().addingTimeInterval(300), arrival: Date().addingTimeInterval(1500),
        boardStop: StopRef(id: 301, name: PreviewTimetable.kingStreet.name, detail: PreviewTimetable.kingStreet.detail),
        alightStop: StopRef(id: 305, name: PreviewTimetable.interchange.name))
    let walk = Walk(
        from: bus.alightStop, to: StopRef(id: 501, name: PreviewTimetable.hilltop.name), metres: 150, start: bus.arrival,
        end: bus.arrival.addingTimeInterval(150))
    let train = Departure(
        tripID: 2, serviceDate: ServiceDate(yyyymmdd: 20270105), route: PreviewTimetable.trainRoute, headsign: PreviewTimetable.city.name,
        departure: walk.end.addingTimeInterval(420), arrival: walk.end.addingTimeInterval(1620), boardStop: walk.to,
        alightStop: StopRef(id: 100, name: PreviewTimetable.city.name, detail: PreviewTimetable.city.detail))
    NavigationStack {
        JourneyDetailView(
            journey: Journey(legs: [.ride(bus), .walk(walk), .ride(train)]),
            session: TimetableSession(timetable: PreviewTimetable(), updater: PreviewUpdater()) { _ in PreviewTimetable() },
            live: nil, now: { Date() })
    }
}
