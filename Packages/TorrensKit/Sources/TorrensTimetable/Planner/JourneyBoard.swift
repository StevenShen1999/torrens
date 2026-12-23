import Foundation
import TorrensCore

/// The numbers the board's rules use. `JourneyOptions` has the ones the rest
/// of the app shares.
enum JourneyRules {
    /// How far ahead one board looks, in seconds. Only journeys that set off
    /// within this long are weighed against each other.
    static let horizon: Int32 = 30 * 3600
    /// How many departure times the first window covers. Each later window
    /// covers twice as many as the one before.
    static let firstWindow = 24
    /// A journey with one more ride has to arrive this many seconds sooner
    /// to be listed beside one that sets off no earlier.
    static let ridePenalty: Int32 = 300
    /// A journey may take this many times as long as the quickest one...
    static let slowFactor: Int32 = 2
    /// ...plus this many seconds.
    static let slowSlack: Int32 = 1800
}

/// Lists the next sensible journeys between two places.
///
/// It searches one *window* of departure times after another until it has
/// enough rows. A window is a number of departure times, not a span of time,
/// so a busy stop costs about as much as a quiet one. Before a window's own
/// times the search runs once from the window's end. That closing run knows
/// the best of everything that sets off later, so a journey the window lists
/// is never beaten by one found afterwards, and the list is final as soon as
/// it is long enough.
struct JourneyBoard {
    let network: JourneyNetwork
    let day: JourneyDay
    let origins: JourneyEnds
    let targets: JourneyEnds
    let maxRides: Int
    private let originLanes: JourneyOriginLanes

    init(network: JourneyNetwork, day: JourneyDay, origins: JourneyEnds, targets: JourneyEnds, maxRides: Int) {
        self.network = network
        self.day = day
        self.origins = origins
        self.targets = targets
        self.maxRides = maxRides
        originLanes = JourneyOriginLanes(day: day, origins: origins)
    }

    /// The first `limit` journeys that set off at or after `time` and less
    /// than `horizon` seconds after it, soonest first.
    ///
    /// - Parameter listingFrom: the time the whole list starts at, when this
    ///   board carries on from an earlier one. See `asDepartures`.
    func journeys(after time: Int32, limit: Int, horizon: Int32 = JourneyRules.horizon, listingFrom: Int32? = nil) -> [FoundJourney] {
        guard limit > 0, origins.ownCount > 0, targets.ownCount > 0 else { return [] }
        var emitted: [FoundJourney] = []
        var listed: [FoundJourney] = []
        var start = time
        var budget = JourneyRules.firstWindow
        let last = time + horizon
        while start < last {
            // The window's departure times, looking further ahead until there
            // are enough of them.
            var span: Int32 = 3600
            var end = min(start + span, last)
            var events = departures(from: start, through: end - 1)
            while events.times.count < budget, end < last {
                span *= 2
                end = min(start + span, last)
                events = departures(from: start, through: end - 1)
            }
            // Latest first, so the window's own times are at the back.
            let first = max(events.times.count - budget, 0)
            if first > 0 { end = events.times[first] + 1 }

            let search = JourneySearch(network: network, day: day, origins: origins, originLanes: originLanes, targets: targets, maxRides: maxRides)
            // Also at the board's own end: what sets off after it, on the
            // next board, can beat a row of this one.
            search.run(from: end)
            let closing = search.takeJourneys()
            // Setting off no later never means arriving later. So what the
            // window's earliest time achieves is the most any of its times
            // can, and once the search has got there the rest of the window
            // has nothing to add. One run on its own finds that out, and saves
            // most of the work where journeys are few.
            var most: [Int32]?
            if let earliestTime = events.times.last {
                let alone = JourneySearch(network: network, day: day, origins: origins, originLanes: originLanes, targets: targets, maxRides: maxRides)
                alone.startKnowing(earliest: search.earliest)
                alone.run(from: earliestTime)
                most = alone.earliest
            }
            for event in first..<events.times.count {
                if search.earliest == most { break }
                search.run(from: events.times[event], lanes: events.lanes[events.laneOffset[event]..<events.laneOffset[event + 1]])
            }
            emitted += Self.markingDrawnOut(search.journeys, known: emitted + search.journeys + closing)

            let kept = Self.sensible(emitted, later: closing).filter { !$0.isDrawnOut }
            listed = asDeparturesListsThem(kept, after: listingFrom ?? time)
            // Enough rows, or nothing at all sets off after this window.
            if listed.count >= limit || closing.isEmpty { break }
            start = end
            budget *= 2
        }
        return Array(listed.prefix(limit))
    }

    /// The rows as they are shown: each direct service as `departures` lists
    /// it (see `asDepartures`), once, and in order of departure.
    ///
    /// The search weighs the journeys it found. Only then is a direct
    /// service moved to its first call, so that the rule changes how a row
    /// reads and not which rows there are. A loop service found at both of
    /// its calls becomes one row.
    func asDeparturesListsThem(_ journeys: [FoundJourney], after time: Int32) -> [FoundJourney] {
        var direct = Set<Int>()
        var rows: [FoundJourney] = []
        for journey in journeys {
            let row = asDepartures(journey, after: time)
            if row.legs.count == 1, case .ride(let ride) = row.legs[0], !direct.insert(ride.trip).inserted { continue }
            rows.append(row)
        }
        return rows.indices.sorted { a, b in
            (rows[a].departure, rows[a].arrival, a) < (rows[b].departure, rows[b].arrival, b)
        }.map { rows[$0] }
    }

    /// The distinct times, from `first` through `last`, at which someone can
    /// set off from the origin and board something without waiting, latest
    /// first, and the lanes that have a trip to board at each.
    func departures(from first: Int32, through last: Int32) -> JourneyDepartures {
        // One number for each departure, so that sorting puts the latest time
        // first and, within a time, the lanes in the order the search takes them.
        var keys: [Int64] = []
        for (slot, stop) in origins.stops.enumerated() {
            let walk = origins.walk[slot]
            for call in Int(day.stopOffset[Int(stop)])..<Int(day.stopOffset[Int(stop) + 1]) {
                let lane = Int(day.stopLane[call])
                let position = Int(day.stopPosition[call])
                let pattern = Int(day.lanePattern[lane])
                let entry = Int(network.patternOffset[pattern]) + position
                // Nobody boards at a pattern's last stop.
                guard network.patternRules[entry] & JourneyNetwork.canBoard != 0, entry + 1 < Int(network.patternOffset[pattern + 1]) else { continue }
                var trip = day.firstTrip(ofLane: lane, leaving: position, notBefore: first + walk, in: network)
                while trip < Int(day.laneOffset[lane + 1]) {
                    let leaves = day.tripStart[trip] + network.timingDeparture[Int(day.tripTiming[trip]) + position]
                    if leaves - walk > last { break }
                    keys.append(Int64(-(leaves - walk)) << 32 | Int64(originLanes.rank[lane]))
                    trip += 1
                }
            }
        }
        keys.sort()

        var found = JourneyDepartures()
        var previous: Int64?
        for key in keys where key != previous {
            previous = key
            let time = Int32(-(key >> 32))
            if found.times.last != time {
                found.times.append(time)
                found.laneOffset.append(found.lanes.count)
            }
            found.lanes.append(originLanes.lanes[Int(key & 0xFFFF_FFFF)])
            found.laneOffset[found.laneOffset.count - 1] = found.lanes.count
        }
        return found
    }

    /// A journey that is one ride and no walk, as `SQLiteTimetable.departures`
    /// lists that service: boarding at its first call at the origin at or
    /// after `time`, and getting off at the first call at the destination
    /// after that. The search can pick another call when a loop service, or a
    /// service through two platforms of one station, calls twice. Any other
    /// journey comes back unchanged.
    func asDepartures(_ journey: FoundJourney, after time: Int32) -> FoundJourney {
        guard journey.legs.count == 1, case .ride(var ride) = journey.legs[0] else { return journey }
        let pattern = Int(day.lanePattern[ride.lane])
        let base = Int(network.patternOffset[pattern])
        let count = network.length(ofPattern: pattern)
        let start = day.tripStart[ride.trip]
        let timing = Int(day.tripTiming[ride.trip])

        var choice: (leaves: Int32, arrives: Int32, board: Int, alight: Int)?
        for board in 0..<count
        where network.patternRules[base + board] & JourneyNetwork.canBoard != 0 && origins.isOwn(network.patternStop[base + board]) {
            let leaves = start + network.timingDeparture[timing + board]
            guard leaves >= time else { continue }
            for alight in (board + 1)..<count
            where network.patternRules[base + alight] & JourneyNetwork.canAlight != 0 && targets.isOwn(network.patternStop[base + alight]) {
                let arrives = start + network.timingArrival[timing + alight]
                if let best = choice, (best.leaves, best.arrives) <= (leaves, arrives) { continue }
                choice = (leaves, arrives, board, alight)
            }
        }
        guard let choice, choice.board != ride.board || choice.alight != ride.alight else { return journey }
        ride.board = choice.board
        ride.alight = choice.alight
        ride.departure = choice.leaves
        ride.arrival = choice.arrives
        return FoundJourney(legs: [.ride(ride)], departure: choice.leaves, arrival: choice.arrives, rides: 1, walk: 0)
    }

    /// Drops a journey when another sets off no earlier and is no worse on
    /// arrival plus `JourneyRules.ridePenalty` for each ride. Of two that are
    /// equal, the one with fewer rides stays, then the one with less walking.
    ///
    /// `later` holds journeys known to set off after all of `journeys`: they
    /// can knock rows out but are not listed themselves.
    static func sensible(_ journeys: [FoundJourney], later: [FoundJourney]) -> [FoundJourney] {
        func cost(_ journey: FoundJourney) -> Int32 {
            journey.arrival + JourneyRules.ridePenalty * Int32(journey.rides)
        }
        // Latest departure first. The position settles what is otherwise
        // equal, so the answer does not depend on how the sort is done.
        let order = journeys.indices.sorted { a, b in
            let (first, second) = (journeys[a], journeys[b])
            return (-first.departure, cost(first), first.rides, first.walk, a) < (-second.departure, cost(second), second.rides, second.walk, b)
        }
        var kept: [FoundJourney] = []
        var best = later.map(cost).min() ?? JourneySearch.never
        for index in order where cost(journeys[index]) < best {
            kept.append(journeys[index])
            best = cost(journeys[index])
        }
        kept.reverse()
        return kept
    }

    /// Marks the journeys that take far longer than the quickest one known:
    /// the last train tonight plus a five-hour wait for the first bus
    /// tomorrow. `known` is what has been found by the end of the journeys'
    /// own window, which is the same however many rows are asked for.
    static func markingDrawnOut(_ journeys: [FoundJourney], known: [FoundJourney]) -> [FoundJourney] {
        guard let quickest = known.map(\.duration).min() else { return journeys }
        return journeys.map { journey in
            var journey = journey
            journey.isDrawnOut = journey.duration > JourneyRules.slowFactor * quickest + JourneyRules.slowSlack
            return journey
        }
    }
}

/// The times someone can set off from the origin and board something.
struct JourneyDepartures {
    /// Distinct, latest first.
    var times: [Int32] = []
    /// The lanes with a trip to board at `times[i]` are entries
    /// `laneOffset[i]..<laneOffset[i + 1]` of `lanes`.
    var lanes: [Int32] = []
    var laneOffset: [Int] = [0]
}

/// The lanes that call at the origin's stops: the ones a journey can start on.
struct JourneyOriginLanes: Sendable {
    /// In the order the search scans them: by the origin's stops, then by lane.
    let lanes: [Int32]
    /// For each lane of the day, its first call at one of the origin's stops,
    /// as a position in its pattern. -1 for a lane that does not call there.
    let position: [Int32]
    /// For each lane of the day, where it is in `lanes`, or -1.
    let rank: [Int32]

    init(day: JourneyDay, origins: JourneyEnds) {
        var lanes: [Int32] = []
        var position = [Int32](repeating: -1, count: day.laneCount)
        var rank = position
        for stop in origins.stops {
            for call in Int(day.stopOffset[Int(stop)])..<Int(day.stopOffset[Int(stop) + 1]) {
                let lane = Int(day.stopLane[call])
                if rank[lane] < 0 {
                    rank[lane] = Int32(lanes.count)
                    lanes.append(Int32(lane))
                    position[lane] = day.stopPosition[call]
                } else if day.stopPosition[call] < position[lane] {
                    position[lane] = day.stopPosition[call]
                }
            }
        }
        self.lanes = lanes
        self.position = position
        self.rank = rank
    }
}
