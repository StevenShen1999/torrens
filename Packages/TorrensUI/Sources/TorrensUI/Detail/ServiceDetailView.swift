import SwiftUI
import TorrensCore

/// Every stop of one service, with the user's part of it picked out.
struct ServiceDetailView: View {
    @State private var model: ServiceDetailModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    private let session: TimetableSession
    private let now: @Sendable () -> Date

    /// `RootView` creates the screen with exactly these arguments. The
    /// service is read from the session's timetable as it is now, and live
    /// times are asked for with that timetable's feed version.
    /// - Parameter live: Live data, or `nil` without a backend: the screen
    ///   then shows the timetable alone.
    init(departure: Departure, session: TimetableSession, live: (any LiveQuerying)?, now: @escaping @Sendable () -> Date) {
        self.session = session
        self.now = now
        let liveTimes = LiveTimesModel(timetable: session.timetable, live: live, now: now)
        _model = State(initialValue: ServiceDetailModel(departure: departure, timetable: session.timetable, liveTimes: liveTimes))
    }

    /// The row the screen last scrolled to by itself.
    @State private var scrolledTo: Int?
    /// Once the user has scrolled, the screen stays where they put it.
    @State private var userHasScrolled = false
    @State private var absence = Absence()
    /// The top of the screen, to scroll back to.
    private static let topID = "detail.top"

    var body: some View {
        // A scroll view, not a list: the stops are one block with a line
        // through them, and a list cannot scroll to a place inside a row.
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    card {
                        header
                            .padding(.vertical, 10)
                            .id(Self.topID)
                        if model.needsNewTimetable {
                            Divider()
                            LiveNoteLink()
                                .padding(.vertical, 10)
                                .accessibilityIdentifier("detail.liveNote")
                        }
                    }
                    stops
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { userHasScrolled = true }
            }
            // Opens with the user's stop at the top, and moves on with the
            // vehicle until the user scrolls for themself.
            .onChange(of: model.scrollTarget, initial: true) { _, target in
                guard target != scrolledTo else { return }
                settle(proxy, animated: scrolledTo != nil)
            }
            // Live times make rows taller. The ones above the user's stop
            // push it down the screen, so it is put back at the top.
            .onChange(of: model.rowShapes) {
                settle(proxy, animated: false)
            }
            .onChange(of: scenePhase) { _, phase in
                // Back after a long time: where the user left the screen is
                // no longer where the vehicle is. Go to the user's part of
                // the trip as it is known now, and follow the vehicle again
                // once the live times are back.
                guard absence.endsLong(with: phase, at: now()) else { return }
                userHasScrolled = false
                scrolledTo = nil
                settle(proxy, animated: false)
            }
        }
        .navigationTitle("Service")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // The part of the service the user rides, drawn on the map.
                NavigationLink(value: Destination.map(Journey(direct: model.departure))) {
                    Label("Map", systemImage: Symbol.map.rawValue)
                }
                .accessibilityIdentifier("detail.map")
            }
        }
        .task { await model.load() }
        // Live times are asked for only while the screen is visible and the
        // app is active: the task is cancelled when either stops being true.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.liveTimes?.poll()
        }
        .onChange(of: session.revision) {
            // The service is from the timetable that was just replaced: its
            // trip id means nothing to the new one.
            model.liveTimes?.retire()
        }
        .catchingUp(session, when: model.needsNewTimetable)
    }

    /// Brings the user's stop to the top of the screen, unless the user has
    /// scrolled for themself. Without a stop to go to (the user boards at
    /// the first one) it goes to the top.
    private func settle(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !userHasScrolled else { return }
        Task { @MainActor in
            // After the rows are laid out as they now are.
            await Task.yield()
            guard !userHasScrolled else { return }
            let target = model.scrollTarget
            scrolledTo = target
            let move = {
                if let target {
                    proxy.scrollTo(target, anchor: .top)
                } else if model.phase == .loaded {
                    proxy.scrollTo(Self.topID, anchor: .top)
                }
            }
            if animated {
                withAnimation { move() }
            } else {
                move()
            }
        }
    }

    /// A block of content on the grouped background, as a list section is.
    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
    }

    /// The corner of a list section on this system.
    private static var cornerRadius: CGFloat {
        if #available(iOS 26, *) { 26 } else { 10 }
    }

    @ViewBuilder private var stops: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 32)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't load this service", systemImage: Symbol.warning.rawValue)
            } description: {
                Text(message)
            } actions: {
                Button("Try again") {
                    Task { await model.load() }
                }
            }
        case .loaded:
            if model.rows.isEmpty {
                ContentUnavailableView {
                    Label("Stops unavailable", systemImage: Symbol.unavailable.rawValue)
                } description: {
                    Text("This service isn't in the current timetable.")
                }
            } else {
                Text("Stops")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 16)
                    .padding(.top, 24)
                    .padding(.bottom, 8)
                    .accessibilityAddTraits(.isHeader)
                let rows = model.rows
                card {
                    ForEach(rows) { row in
                        CallRowView(row: row, isFirst: row.id == rows.first?.id, isLast: row.id == rows.last?.id, lineColor: lineColor)
                            .accessibilityIdentifier("detail.call.\(row.call.sequence)")
                            .id(row.id)
                    }
                }
            }
        }
    }

    /// The route's own colour for the line through the stops, where it shows.
    private var lineColor: Color {
        RouteColors.line(colorHex: model.departure.route.colorHex, onDarkBackground: colorScheme == .dark).map { Color($0) } ?? .primary
    }

    private var header: some View {
        let departure = model.departure
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    RouteBadge(route: departure.route)
                    Text(departure.headsign)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    RouteBadge(route: departure.route)
                    Text(departure.headsign)
                        .font(.title3.weight(.semibold))
                }
            }
            Text("\(departure.route.mode.label) · \(TimeText.weekdayAndDay(departure.departure))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ServiceNote(mode: departure.route.mode)
            if let line = model.liveLine {
                LiveLine(text: line, isLate: model.isLate)
                    .accessibilityIdentifier("detail.liveHeader")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One stop on the line: a dot, the stop, and its time. A stop the vehicle
/// is still to reach shows when it is now expected there; one it has passed
/// is dimmed like the stops before the user boards.
private struct CallRowView: View {
    let row: CallRow
    let isFirst: Bool
    let isLast: Bool
    let lineColor: Color

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isDimmed: Bool { row.role == .before || row.role == .after || row.isPassed }
    private var isHighlighted: Bool { row.role == .board || row.role == .alight }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            marker
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    stop
                    time(alignment: .leading, isStacked: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            } else {
                // The timetable time sits beside "2 min late" when the stop's
                // name leaves it the room, and above it when the name would
                // otherwise wrap.
                ViewThatFits(in: .horizontal) {
                    columns(isStacked: false)
                    columns(isStacked: true)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spoken())
    }

    /// The stop on the left and its time on the right.
    private func columns(isStacked: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            stop
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            time(alignment: .trailing, isStacked: isStacked)
                .padding(.vertical, 10)
        }
    }

    /// The line runs the full height of the row, so consecutive rows join up.
    /// It stops at the dot on the first and last stops.
    private var marker: some View {
        let dot: CGFloat = isHighlighted ? 16 : 10
        return VStack(spacing: 0) {
            Rectangle()
                .fill(lineStyle(for: .before))
                .frame(width: 4, height: 14)
                .opacity(isFirst ? 0 : 1)
            Circle()
                .strokeBorder(lineColor.opacity(isDimmed ? 0.35 : 1), lineWidth: isHighlighted ? 0 : 3)
                .background(Circle().fill(isHighlighted ? lineColor.opacity(row.isPassed ? 0.35 : 1) : Color(.secondarySystemGroupedBackground)))
                .frame(width: dot, height: dot)
                .padding(.vertical, isHighlighted ? -3 : 0)
            Rectangle()
                .fill(lineStyle(for: .after))
                .frame(width: 4)
                .frame(maxHeight: .infinity)
                .opacity(isLast ? 0 : 1)
        }
        // Decoration: it keeps its size so large text gets the width.
        .frame(width: 22)
        .accessibilityHidden(true)
    }

    /// The line is faint outside the part of the service the user rides.
    private func lineStyle(for half: CallRole) -> Color {
        let faint: Bool
        switch (row.role, half) {
        case (.before, _), (.after, _), (.board, .before), (.alight, .after): faint = true
        default: faint = row.isPassed
        }
        return lineColor.opacity(faint ? 0.35 : 1)
    }

    private var stop: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.call.stop.name)
                .fontWeight(isHighlighted ? .semibold : .regular)
                .foregroundStyle(isDimmed ? .secondary : .primary)
            if let roleLabel = row.roleLabel {
                Text(roleLabel)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(row.isPassed ? .secondary : .primary)
            }
            if isHighlighted, let description = TripText.stopDescription(row.call.stop) {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The time, and under a live one how late it is, with the timetable
    /// time it took the place of when the two differ by a minute or more.
    private func time(alignment: HorizontalAlignment, isStacked: Bool) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            // A live time is slanted and in the live colour, so it is not
            // taken for the timetable's.
            Text(TimeText.clock(row.shownTime))
                .fontWeight(isHighlighted ? .semibold : .regular)
                .italic(row.live != nil)
                .monospacedDigit()
                .foregroundStyle(timeStyle)
            if let live = row.live {
                liveStatus(live, isStacked: isStacked, alignment: alignment)
                    .font(.footnote.weight(.medium))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(live.status)
                    .accessibilityIdentifier("detail.live.\(row.call.sequence)")
            }
        }
    }

    /// The colour of the row's time: the live colour for a live time, a
    /// little fainter on a stop outside the user's ride.
    private var timeStyle: AnyShapeStyle {
        if let live = row.live { return AnyShapeStyle(LiveStyle.color(for: live).opacity(isDimmed ? 0.75 : 1)) }
        return isDimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
    }

    /// "2 min late", with the struck-out timetable time when that is kept:
    /// before it on one line, or above it when stacked.
    @ViewBuilder
    private func liveStatus(_ live: LiveTime, isStacked: Bool, alignment: HorizontalAlignment) -> some View {
        let status = Text(live.status).foregroundStyle(timeStyle)
        if let replaced = row.replacedTime {
            let timetable = Text(TimeText.clock(replaced))
                .strikethrough()
                .foregroundStyle(.secondary)
            if isStacked {
                VStack(alignment: alignment, spacing: 2) {
                    timetable
                    status
                }
            } else {
                Text("\(timetable) \(status)")
                    .lineLimit(1)
            }
        } else {
            status
        }
    }
}
