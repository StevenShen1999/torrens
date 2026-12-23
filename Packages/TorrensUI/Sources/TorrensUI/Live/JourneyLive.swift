import Foundation
import TorrensCore

/// What live times change about a whole journey: when to set off, when you
/// get there, and whether a change of vehicle may be missed. Empty when
/// there is no live data, and the journey then reads as the timetable has it.
struct JourneyLive: Equatable, Sendable {
    /// When to set off, from the first ride's live departure. A journey that
    /// starts with a walk sets off as much later as its first ride leaves.
    var departure: LiveTime?
    /// When you get there, from the last ride's live arrival, moved likewise
    /// when the journey ends with a walk.
    var arrival: LiveTime?
    /// The changes that may be missed, each as the position in `Journey.legs`
    /// of the ride you would miss.
    var changesAtRisk: [Int] = []
    /// The first ride has passed the stop you board at: the journey can no
    /// longer be started, even when the timetable says it has yet to leave.
    var hasLeft = false

    init() {}

    /// - Parameter times: The live times of a ride, or `nil` without any.
    init(_ journey: Journey, times: (Departure) -> LiveRideTimes?) {
        var rides: [(index: Int, ride: Departure, live: LiveRideTimes?)] = []
        for (index, leg) in journey.legs.enumerated() {
            if case .ride(let ride) = leg { rides.append((index, ride, times(ride))) }
        }
        hasLeft = rides.first?.live?.hasLeft ?? false
        if let first = rides.first, let leaves = first.live?.departure {
            let delay = leaves.time.timeIntervalSince(leaves.scheduled)
            departure = LiveTime(time: journey.departure.addingTimeInterval(delay), scheduled: journey.departure)
        }
        if let last = rides.last, let arrives = last.live?.arrival {
            let delay = arrives.time.timeIntervalSince(arrives.scheduled)
            arrival = LiveTime(time: journey.arrival.addingTimeInterval(delay), scheduled: journey.arrival)
        }
        for (from, onward) in zip(rides, rides.dropFirst()) {
            // Only live times can show that a change will be missed.
            guard let arrives = from.live?.arrival?.time else { continue }
            let walking = journey.legs[(from.index + 1)..<onward.index].reduce(0.0) { total, leg in
                if case .walk(let walk) = leg { total + walk.end.timeIntervalSince(walk.start) } else { total }
            }
            let ready = arrives.addingTimeInterval(walking + TimeInterval(JourneyOptions.changeBufferSeconds))
            let leaves = onward.live?.departure?.time ?? onward.ride.departure
            if ready > leaves { changesAtRisk.append(onward.index) }
        }
    }

    /// When to set off: the live time when there is one.
    func departure(of journey: Journey) -> Date { departure?.time ?? journey.departure }

    /// When you get there: the live time when there is one.
    func arrival(of journey: Journey) -> Date { arrival?.time ?? journey.arrival }

    /// From setting off to getting there, by the clock times the screen
    /// shows: live ones where there are any.
    func totalSeconds(of journey: Journey) -> TimeInterval {
        TimeText.secondsShown(from: departure(of: journey), to: arrival(of: journey))
    }

    /// The moment the journey can no longer be started: its live departure
    /// when that is later than the timetabled one. A service running early
    /// keeps its timetabled time.
    func lastChance(for journey: Journey) -> Date { max(journey.departure, departure(of: journey)) }

    /// `true` once it is too late to set off on the journey: its first ride
    /// has left, or its departure has passed and so has its live departure
    /// when that is the later one.
    func hasGone(_ journey: Journey, at date: Date) -> Bool {
        hasLeft || lastChance(for: journey) < date
    }

    var isAtRisk: Bool { !changesAtRisk.isEmpty }

    /// "Live · 2 min late", or `nil` without a live time.
    var line: String? { LiveText.line(departure: departure, arrival: arrival) }
}
