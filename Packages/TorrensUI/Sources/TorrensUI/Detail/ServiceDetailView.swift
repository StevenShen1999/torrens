import SwiftUI
import TorrensCore

/// Every stop of one service, with the user's part of it picked out.
struct ServiceDetailView: View {
    @State private var model: ServiceDetailModel
    @Environment(\.colorScheme) private var colorScheme

    init(departure: Departure, timetable: any TimetableQuerying) {
        _model = State(initialValue: ServiceDetailModel(departure: departure, timetable: timetable))
    }

    var body: some View {
        List {
            Section {
                header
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
                        VStack(spacing: 0) {
                            ForEach(model.rows) { row in
                                CallRowView(
                                    row: row, isFirst: row.id == model.rows.first?.id, isLast: row.id == model.rows.last?.id, lineColor: lineColor
                                )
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
        .task { await model.load() }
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
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One stop on the line: a dot, the stop, and its time.
private struct CallRowView: View {
    let row: CallRow
    let isFirst: Bool
    let isLast: Bool
    let lineColor: Color

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isDimmed: Bool { row.role == .before || row.role == .after }
    private var isHighlighted: Bool { row.role == .board || row.role == .alight }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            marker
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    stop
                    time
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            } else {
                stop
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
                time
                    .padding(.vertical, 10)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenSummary)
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
                .background(Circle().fill(isHighlighted ? lineColor : Color(.secondarySystemGroupedBackground)))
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
        default: faint = false
        }
        return lineColor.opacity(faint ? 0.35 : 1)
    }

    private var stop: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.call.stop.name)
                .fontWeight(isHighlighted ? .semibold : .regular)
                .foregroundStyle(isDimmed ? .secondary : .primary)
            if let roleLabel {
                Text(roleLabel)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            if isHighlighted, let description = TripText.stopDescription(row.call.stop) {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var time: some View {
        Text(TimeText.clock(row.time))
            .fontWeight(isHighlighted ? .semibold : .regular)
            .monospacedDigit()
            .foregroundStyle(isDimmed ? .secondary : .primary)
    }

    private var roleLabel: String? {
        switch row.role {
        case .board: "Board here"
        case .alight: "Get off here"
        case .before, .onboard, .after: nil
        }
    }

    private var spokenSummary: String {
        var parts = [row.call.stop.name, TimeText.clock(row.time)]
        if let roleLabel { parts.append(roleLabel) }
        if isHighlighted, let description = TripText.stopDescription(row.call.stop) { parts.append(description) }
        switch row.role {
        case .before: parts.append("before you board")
        case .after: parts.append("after you get off")
        case .board, .onboard, .alight: break
        }
        return parts.joined(separator: ", ")
    }
}
