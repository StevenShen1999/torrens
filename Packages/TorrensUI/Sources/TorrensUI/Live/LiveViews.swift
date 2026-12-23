import SwiftUI
import TorrensCore

/// The "Live" mark with what the live times say: "Live · 2 min late". The
/// mark's colour repeats what the words say: green on time or early, orange
/// when late.
struct LiveLine: View {
    let text: String
    let isLate: Bool

    var body: some View {
        // Not a Label: inside a list row a Label gets the list's wide icon
        // column and pulls the row separator in with it.
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(.live)
                .foregroundStyle(isLate ? .orange : .green)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(.footnote.weight(.medium))
        // One element, so an identifier on the line names one thing.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// Colours for text that is live rather than from the timetable: green on
/// time or early, orange when late, as on the "Live" mark. Darker than the
/// system colours on a light background, where those are too pale to read
/// as text.
enum LiveStyle {
    static let onTime = Color(
        UIColor { $0.userInterfaceStyle == .dark ? .systemGreen : UIColor(red: 0.05, green: 0.48, blue: 0.2, alpha: 1) })
    static let late = Color(
        UIColor { $0.userInterfaceStyle == .dark ? .systemOrange : UIColor(red: 0.72, green: 0.33, blue: 0, alpha: 1) })

    static func color(for time: LiveTime) -> Color {
        time.minutesLate > 0 ? late : onTime
    }
}

extension JourneyLive {
    /// Whether the journey sets off or arrives a minute or more late.
    var isLate: Bool { (departure?.minutesLate ?? 0) > 0 || (arrival?.minutesLate ?? 0) > 0 }
}

/// "Connection at risk": live times show that a change may be missed.
struct ConnectionRiskNote: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(.warning)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(LiveText.connectionAtRisk)
        }
        .font(.footnote.weight(.medium))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LiveText.connectionAtRisk)
    }
}

/// The one quiet line a screen shows when the backend is on a newer
/// timetable than the one installed. It opens the About screen, where the
/// timetable is updated.
struct LiveNoteLink: View {
    var body: some View {
        NavigationLink(value: Destination.about) {
            Text(LiveText.outdatedNote)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
