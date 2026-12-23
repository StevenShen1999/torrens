import SwiftUI
import TorrensCore

/// Every stop of one service, with the user's part of it picked out.
struct ServiceDetailView: View {
    @State private var model: ServiceDetailModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    private let session: TimetableSession

    /// `RootView` creates the screen with exactly these arguments. The
    /// service is read from the session's timetable as it is now, and live
    /// times are asked for with that timetable's feed version.
    /// - Parameter live: Live data, or `nil` without a backend: the screen
    ///   then shows the timetable alone.
    init(departure: Departure, session: TimetableSession, live: (any LiveQuerying)?, now: @escaping @Sendable () -> Date) {
        self.session = session
        let liveTimes = LiveTimesModel(timetable: session.timetable, live: live, now: now)
        _model = State(initialValue: ServiceDetailModel(departure: departure, timetable: session.timetable, liveTimes: liveTimes))
    }

    var body: some View {
        List {
            Section {
                header
                if model.needsNewTimetable {
                    LiveNoteLink()
                        .accessibilityIdentifier("detail.liveNote")
                }
            }
            Section {
                switch model.phase {
                case .loading:
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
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
                    .listRowBackground(Color.clear)
                case .loaded:
                    if model.rows.isEmpty {
                        ContentUnavailableView {
                            Label("Stops unavailable", systemImage: Symbol.unavailable.rawValue)
                        } description: {
                            Text("This service isn't in the current timetable.")
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        // One list row for all the stops, so the line through
                        // them runs unbroken.
                        let rows = model.rows
                        VStack(spacing: 0) {
                            ForEach(rows) { row in
                                CallRowView(row: row, isFirst: row.id == rows.first?.id, isLast: row.id == rows.last?.id, lineColor: lineColor)
                                    .accessibilityIdentifier("detail.call.\(row.call.sequence)")
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    }
                }
            } header: {
                if model.phase == .loaded && !model.rows.isEmpty {
                    Text("Stops")
                }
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
            Text(TimeText.clock(row.shownTime))
                .fontWeight(isHighlighted ? .semibold : .regular)
                .monospacedDigit()
                .foregroundStyle(isDimmed ? .secondary : .primary)
            if let live = row.live {
                liveStatus(live, isStacked: isStacked, alignment: alignment)
                    .font(.footnote.weight(.medium))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(live.status)
                    .accessibilityIdentifier("detail.live.\(row.call.sequence)")
            }
        }
    }

    /// "2 min late", with the struck-out timetable time when that is kept:
    /// before it on one line, or above it when stacked.
    @ViewBuilder
    private func liveStatus(_ live: LiveTime, isStacked: Bool, alignment: HorizontalAlignment) -> some View {
        let status = Text(live.status).foregroundStyle(isDimmed ? .secondary : .primary)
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
