import SwiftUI
import TorrensCore

/// One journey on the board: when you set off and arrive, the rides in
/// order, how many changes, and where the first ride boards. Live times take
/// the timetable's place where there are any; without them the row is the
/// timetable alone.
struct JourneyRow: View {
    let journey: Journey
    let now: Date
    var live = JourneyLive()
    /// The row's position on the board, for the live line's identifier.
    var index = 0

    private var summary: JourneySummary { JourneySummary(journey) }

    var body: some View {
        let summary = summary
        let departure = live.departure(of: journey)
        let arrival = live.arrival(of: journey)
        VStack(alignment: .leading, spacing: 6) {
            // Times and countdown side by side when they fit; stacked at
            // large text sizes.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    JourneyTimes(departure: departure, arrival: arrival)
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 2) {
                        JourneyCountdown(departure: departure, now: now)
                        JourneyTotal(departure: departure, arrival: arrival)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    JourneyCountdown(departure: departure, now: now)
                    JourneyTimes(departure: departure, arrival: arrival)
                    JourneyTotal(departure: departure, arrival: arrival)
                }
            }
            if let line = live.line {
                LiveLine(text: line, isLate: live.isLate)
                    .accessibilityIdentifier("board.live.\(index)")
            }
            if live.isAtRisk {
                ConnectionRiskNote()
            }
            rides(summary)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.changesText)
                if let walk = summary.firstWalkText {
                    Text(walk)
                }
                if let boarding = summary.boardingText {
                    Text(boarding)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            ForEach(summary.serviceNoteModes, id: \.self) { mode in
                ServiceNote(mode: mode)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.spoken(now: now, live: live))
    }

    /// The route badges. A direct service also says where it is heading, as
    /// its badge alone does not give the direction.
    @ViewBuilder
    private func rides(_ summary: JourneySummary) -> some View {
        if summary.isDirect, let ride = journey.rides.first {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    JourneyStrip(steps: summary.steps)
                    Text(ride.headsign)
                        .lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    JourneyStrip(steps: summary.steps)
                    Text(ride.headsign)
                }
            }
        } else {
            JourneyStrip(steps: summary.steps)
        }
    }
}

/// When a journey sets off and when it arrives: "10:15 am → 11:05 am". On
/// its own so live times can take the timetable's place.
struct JourneyTimes: View {
    let departure: Date
    let arrival: Date

    var body: some View {
        let leaves = Text(TimeText.clock(departure)).fontWeight(.semibold)
        let arrives = Text(TimeText.clock(arrival))
        Text("\(leaves) \(Text("→ \(arrives)").foregroundStyle(.secondary))")
            .monospacedDigit()
    }
}

/// How long a journey takes from setting off to getting there, by the times
/// shown beside it: "1 h 37 min total". Sits under the countdown, and the
/// "total" keeps the two apart.
struct JourneyTotal: View {
    let departure: Date
    let arrival: Date

    var body: some View {
        Text("\(TimeText.duration(TimeText.secondsShown(from: departure, to: arrival))) total")
            .font(.footnote)
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(.secondary)
    }
}

/// How long until a journey sets off: "in 6 min". More than two hours out the
/// countdown is a clock time, which repeats the time beside it, so it steps
/// back.
struct JourneyCountdown: View {
    let departure: Date
    let now: Date

    var body: some View {
        let isSoon = departure.timeIntervalSince(now) <= 2 * 3600
        Text(TimeText.countdown(to: departure, now: now))
            .font(.title3.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(isSoon ? .primary : .secondary)
    }
}
