import Foundation
import Observation
import TorrensCore

/// Time spent standing at a stop between two legs of a journey.
struct JourneyWait: Hashable, Sendable {
    /// Where you wait: the stop the next leg starts from.
    var stop: StopRef
    var seconds: TimeInterval
    /// `true` between two rides: a change of vehicle at one stop. `false` for
    /// time to spare around a walk.
    var isChange: Bool

    /// "Change at Hilltop Station" or "Wait at Hilltop Station".
    var title: String { "\(isChange ? "Change" : "Wait") at \(stop.name)" }

    /// "5 min wait". Rounded down, so nobody is promised time they lack.
    var detail: String { "\(TimeText.duration(seconds)) wait" }

    var spoken: String { "\(title), \(TimeText.spokenDuration(seconds)) wait" }
}

/// One row of the journey screen: a leg, or the wait before the next one.
struct JourneyPart: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case ride(Departure)
        case walk(Walk)
        case wait(JourneyWait)
    }

    var kind: Kind
    /// The leg's position in `Journey.legs`. For a wait, the leg it follows.
    var legIndex: Int

    var id: String {
        switch kind {
        case .ride, .walk: "leg-\(legIndex)"
        case .wait: "wait-\(legIndex)"
        }
    }

    var isRide: Bool {
        if case .ride = kind { true } else { false }
    }

    /// How long the leg or the wait lasts.
    var seconds: TimeInterval {
        switch kind {
        case .ride(let ride): ride.arrival.timeIntervalSince(ride.departure)
        case .walk(let walk): walk.end.timeIntervalSince(walk.start)
        case .wait(let wait): wait.seconds
        }
    }

    /// The row as VoiceOver should say it.
    /// - Parameters:
    ///   - live: A ride's live times, said as such with how late they are.
    ///   - isAtRisk: For a walk or a wait: the change it is part of may be
    ///     missed.
    func spoken(live: LiveRideTimes? = nil, isAtRisk: Bool = false, locale: Locale = .current) -> String {
        let risk = isAtRisk ? ", \(LiveText.connectionAtRisk.lowercased())" : ""
        switch kind {
        case .ride(let ride):
            var parts = ["\(ride.route.mode.label) \(ride.route.badgeText) to \(ride.headsign)"]
            parts.append(Self.spokenStop("board at", ride.boardStop, at: ride.departure, live: live?.departure, locale: locale))
            parts.append(Self.spokenStop("get off at", ride.alightStop, at: ride.arrival, live: live?.arrival, locale: locale))
            parts.append(TimeText.spokenDuration(seconds, rounding: .up))
            if let note = ride.route.mode.serviceNote { parts.append(note) }
            return parts.joined(separator: ", ")
        case .walk(let walk):
            return
                "Walk \(TripText.spokenDistance(metres: walk.metres)), \(TimeText.spokenDuration(seconds, rounding: .up)), from \(walk.from.name) to \(walk.to.name)\(risk)"
        case .wait(let wait):
            return wait.spoken + risk
        }
    }

    private static func spokenStop(_ verb: String, _ stop: StopRef, at time: Date, live: LiveTime?, locale: Locale) -> String {
        var parts = ["\(verb) \(stop.name)", LiveText.spokenClock(time, live: live, locale: locale)]
        if let description = TripText.stopDescription(stop) { parts.append(description) }
        return parts.joined(separator: ", ")
    }
}

/// One journey, leg by leg, with the waits between the legs worked out and
/// live times where there are any.
@MainActor
@Observable
final class JourneyDetailModel {
    let journey: Journey
    let summary: JourneySummary
    /// The legs in order, with a wait wherever there is time between two.
    let parts: [JourneyPart]
    /// Live times for the journey's rides. `nil` shows the timetable alone.
    let liveTimes: LiveTimesModel?

    /// A gap shorter than this after a walk is not worth a row.
    static let shortestWaitShown: TimeInterval = 60

    init(journey: Journey, liveTimes: LiveTimesModel? = nil) {
        self.journey = journey
        self.liveTimes = liveTimes
        summary = JourneySummary(journey)
        parts = Self.parts(for: journey)
    }

    /// What live times change about the whole journey. Empty without any.
    var live: JourneyLive {
        JourneyLive(journey) { liveTimes?.times(for: $0) }
    }

    /// A ride's live times, or `nil` without any.
    func liveTimes(for ride: Departure) -> LiveRideTimes? {
        liveTimes?.times(for: ride)
    }

    /// The backend is on a newer timetable than the journey's: the screen
    /// says to update.
    var needsNewTimetable: Bool { liveTimes?.needsNewTimetable ?? false }

    /// The rows that say a change may be missed: for each change at risk,
    /// the wait or walk right before the ride you would miss.
    var partsAtRisk: Set<String> {
        let missed = live.changesAtRisk
        var ids: Set<String> = []
        for (index, part) in parts.enumerated() where index > 0 && part.isRide && missed.contains(part.legIndex) && !parts[index - 1].isRide {
            ids.insert(parts[index - 1].id)
        }
        return ids
    }

    /// Where the journey starts: the first stop you walk from or board at.
    var originName: String {
        switch journey.legs.first {
        case .ride(let ride): ride.boardStop.name
        case .walk(let walk): walk.from.name
        case nil: ""
        }
    }

    /// Where the journey ends: the last stop you get off at or walk to.
    var destinationName: String {
        switch journey.legs.last {
        case .ride(let ride): ride.alightStop.name
        case .walk(let walk): walk.to.name
        case nil: ""
        }
    }

    /// The parts as the screen groups them: every ride on its own, and what
    /// lies between two rides (walks and waits) together.
    var groups: [[JourneyPart]] {
        var groups: [[JourneyPart]] = []
        for part in parts {
            if !part.isRide, let last = groups.indices.last, groups[last].allSatisfy({ !$0.isRide }) {
                groups[last].append(part)
            } else {
                groups.append([part])
            }
        }
        return groups
    }

    /// `false` once it is too late to set off, when a countdown would only
    /// ever say "Now". Goes by the live departure when there is one.
    func showsCountdown(at now: Date) -> Bool {
        !live.hasLeft && live.departure(of: journey) >= now
    }

    /// The header for VoiceOver: from, to, when, how long, how many changes.
    /// Live times are said as such, with how late they are.
    func spokenHeader(now: Date, locale: Locale = .current) -> String {
        let live = live
        var parts = ["\(originName) to \(destinationName)"]
        let clock = LiveText.spokenClock(journey.departure, live: live.departure, locale: locale)
        if showsCountdown(at: now) {
            parts.append("leaves \(TimeText.spokenCountdown(to: live.departure(of: journey), now: now, locale: locale)), \(clock)")
        } else {
            parts.append("left \(clock)")
        }
        parts.append("arrives \(LiveText.spokenClock(journey.arrival, live: live.arrival, locale: locale))")
        if live.isAtRisk { parts.append(LiveText.connectionAtRisk.lowercased()) }
        parts.append("takes \(TimeText.spokenDuration(live.totalSeconds(of: journey))), \(summary.changesText)")
        parts.append(summary.steps.map(\.spoken).joined(separator: ", then "))
        return parts.joined(separator: ", ")
    }

    /// Every leg, with a wait before each one that does not start the moment
    /// the previous one ends. Two rides in a row are a change at one stop, so
    /// they always get their wait; around a walk only a wait of a minute or
    /// more is shown.
    static func parts(for journey: Journey) -> [JourneyPart] {
        var parts: [JourneyPart] = []
        for (index, leg) in journey.legs.enumerated() {
            if index > 0 {
                let previous = journey.legs[index - 1]
                let gap = leg.start.timeIntervalSince(previous.end)
                let isChange = previous.isRide && leg.isRide
                if isChange || gap >= shortestWaitShown {
                    let wait = JourneyWait(stop: leg.startStop, seconds: max(gap, 0), isChange: isChange)
                    parts.append(JourneyPart(kind: .wait(wait), legIndex: index - 1))
                }
            }
            switch leg {
            case .ride(let ride): parts.append(JourneyPart(kind: .ride(ride), legIndex: index))
            case .walk(let walk): parts.append(JourneyPart(kind: .walk(walk), legIndex: index))
            }
        }
        return parts
    }
}

extension Leg {
    fileprivate var isRide: Bool {
        if case .ride = self { true } else { false }
    }

    /// The stop the leg starts from.
    fileprivate var startStop: StopRef {
        switch self {
        case .ride(let ride): ride.boardStop
        case .walk(let walk): walk.from
        }
    }
}
