import Foundation
import TorrensCore

/// One thing a journey strip draws: a ride's route badge, or what happens
/// between two rides.
enum JourneyStep: Hashable, Sendable {
    case ride(RouteInfo)
    /// A walk between two stops, or at either end of the journey.
    case walk(metres: Int)
    /// A change of vehicle at the same stop.
    case change

    /// How VoiceOver says it: "Bus B1", "walk 150 metres", "change".
    var spoken: String {
        switch self {
        case .ride(let route): "\(route.mode.label) \(route.badgeText)"
        case .walk(let metres): "walk \(TripText.spokenDistance(metres: metres))"
        case .change: "change"
        }
    }
}

/// A journey in a few words, for a board row and the journey screen's header.
struct JourneySummary: Equatable, Sendable {
    let journey: Journey

    init(_ journey: Journey) {
        self.journey = journey
    }

    /// The rides in order, with a walk or a change between them. A journey
    /// that begins or ends with a walk begins or ends with `.walk`.
    var steps: [JourneyStep] {
        var steps: [JourneyStep] = []
        var lastWasRide = false
        for leg in journey.legs {
            switch leg {
            case .ride(let ride):
                if lastWasRide { steps.append(.change) }
                steps.append(.ride(ride.route))
                lastWasRide = true
            case .walk(let walk):
                steps.append(.walk(metres: walk.metres))
                lastWasRide = false
            }
        }
        return steps
    }

    var isDirect: Bool { journey.changes == 0 }

    /// "Direct", "1 change" or "2 changes".
    var changesText: String { TripText.changes(journey.changes) }

    /// From setting off to getting there, walks and waits included.
    var totalSeconds: TimeInterval { journey.arrival.timeIntervalSince(journey.departure) }

    /// The walk the journey starts with, if it starts with one.
    var firstWalk: Walk? {
        if case .walk(let walk) = journey.legs.first { walk } else { nil }
    }

    /// "Walk 150 m to Hilltop Station", for a journey that starts on foot.
    var firstWalkText: String? {
        firstWalk.map { "Walk \(TripText.distance(metres: $0.metres)) to \($0.to.name)" }
    }

    /// "Board at 10 King St, City": where the first ride leaves from.
    var boardingText: String? {
        journey.rides.first.flatMap { TripText.stopDescription($0.boardStop) }.map { "Board at \($0)" }
    }

    /// "Booking may be required" and the like, once for each kind of ride.
    var serviceNoteModes: [Mode] {
        var seen: Set<String> = []
        return journey.rides.map(\.route.mode).filter { mode in
            guard let note = mode.serviceNote else { return false }
            return seen.insert(note).inserted
        }
    }

    /// The whole row for VoiceOver: what to catch, when it leaves and
    /// arrives, how many changes, and where to board. Live times are said
    /// as such, with how late they are, and so is a change that may be
    /// missed.
    func spoken(now: Date, live: JourneyLive = JourneyLive(), locale: Locale = .current) -> String {
        let said = steps.enumerated().map { index, step in
            switch step {
            // A direct service is known by where it is heading.
            case .ride: if isDirect, let ride = journey.rides.first { return "\(step.spoken) to \(ride.headsign)" }
            // A walk that starts the journey says where it leads.
            case .walk: if index == 0, let firstWalk { return "\(step.spoken) to \(firstWalk.to.name)" }
            case .change: break
            }
            return step.spoken
        }
        var parts = [said.joined(separator: ", then ")]
        let countdown = TimeText.spokenCountdown(to: live.departure(of: journey), now: now, locale: locale)
        parts.append("leaves \(countdown), \(LiveText.spokenClock(journey.departure, live: live.departure, locale: locale))")
        parts.append("arrives \(LiveText.spokenClock(journey.arrival, live: live.arrival, locale: locale))")
        if live.isAtRisk { parts.append(LiveText.connectionAtRisk.lowercased()) }
        parts.append("\(changesText), takes \(TimeText.spokenDuration(live.totalSeconds(of: journey)))")
        if let boardingText { parts.append(boardingText) }
        parts.append(contentsOf: serviceNoteModes.compactMap(\.serviceNote))
        return parts.joined(separator: ", ")
    }
}
