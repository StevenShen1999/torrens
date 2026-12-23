import Foundation
import TorrensCore

/// One end of a search: the stops of a place, and the stops a walking link
/// away from them.
struct JourneyEnds: Sendable {
    /// The place's own stops first, then the linked ones, each once.
    private(set) var stops: [Int32] = []
    /// Seconds on foot between each stop and the place. 0 for its own stops.
    private(set) var walk: [Int32] = []
    private(set) var metres: [Int32] = []
    /// The stop of the place that the walk joins. The stop itself when it is
    /// one of the place's own.
    private(set) var own: [Int32] = []
    private(set) var ownCount = 0
    private var slots: [Int32: Int] = [:]

    /// - Parameter other: the place at the other end of the search. Its own
    ///   stops are not a walk away from this one: walking to the destination's
    ///   stop to board there, or riding back to the origin's stop to walk
    ///   from it, is no journey.
    init(network: JourneyNetwork, place: Int, apartFrom other: Int) {
        let others = Set(network.stops(ofPlace: other))
        for stop in network.stops(ofPlace: place) where slots[stop] == nil {
            slots[stop] = stops.count
            stops.append(stop)
            walk.append(0)
            metres.append(0)
            own.append(stop)
        }
        ownCount = stops.count
        for stop in stops[..<ownCount] {
            for entry in Int(network.linkOffset[Int(stop)])..<Int(network.linkOffset[Int(stop) + 1]) {
                let other = network.linkStop[entry]
                let seconds = network.linkSeconds[entry]
                if others.contains(other) { continue }
                if let slot = slots[other] {
                    // A stop near two platforms is reached from the nearer one.
                    guard slot >= ownCount, seconds < walk[slot] else { continue }
                    walk[slot] = seconds
                    metres[slot] = network.linkMetres[entry]
                    own[slot] = stop
                } else {
                    slots[other] = stops.count
                    stops.append(other)
                    walk.append(seconds)
                    metres.append(network.linkMetres[entry])
                    own.append(stop)
                }
            }
        }
    }

    /// Where `stop` is in the arrays, or `nil` if it is not at this end.
    func slot(of stop: Int32) -> Int? {
        slots[stop]
    }

    func isOwn(_ stop: Int32) -> Bool {
        slots[stop].map { $0 < ownCount } ?? false
    }
}

/// A journey as the search finds it. Stops are indexes into the network,
/// times are seconds after the day's zero.
struct FoundJourney: Sendable {
    var legs: [FoundLeg]
    var departure: Int32
    var arrival: Int32
    var rides: Int
    /// Seconds on foot, over all its walks.
    var walk: Int32
    /// Takes far longer than the quickest journey known when it was found.
    /// Settled then and not again, so a longer list has the same rows as a
    /// shorter one.
    var isDrawnOut = false

    var duration: Int32 { arrival - departure }
}

enum FoundLeg: Sendable {
    case ride(FoundRide)
    case walk(FoundWalk)
}

struct FoundRide: Sendable {
    var lane: Int
    /// An index into the day's trip arrays.
    var trip: Int
    /// Positions in the lane's pattern.
    var board: Int
    var alight: Int
    var departure: Int32
    var arrival: Int32
}

struct FoundWalk: Sendable {
    var from: Int32
    var to: Int32
    var metres: Int32
    var start: Int32
    var end: Int32
}

/// A range search for journeys between two places on one day (range-RAPTOR).
///
/// `run(from:)` finds, for each number of rides, the earliest arrival of a
/// journey that sets off at a given time. Called with later times first, it
/// keeps what it learned: a journey is reported only when it arrives sooner
/// than every journey with as many rides that sets off later. So each run is
/// cheap, and the journeys reported are the ones worth listing.
///
/// A lane of the day (a pattern's trips that never overtake each other) is
/// what RAPTOR calls a route.
///
/// The labels are plain memory that the search owns, not arrays: the scan
/// reads and writes them millions of times for one board, and an array would
/// check its bounds and its owner each time.
final class JourneySearch {
    private let network: JourneyNetwork
    private let day: JourneyDay
    private let origins: JourneyEnds
    private let originLanes: JourneyOriginLanes
    private let targets: JourneyEnds
    private let maxRides: Int
    private let stopCount: Int
    private var hasRun = false

    /// Walking time from each stop to the destination, or -1 for a stop that
    /// is not at that end.
    private let egress: UnsafeMutablePointer<Int32>

    // The labels, one row of `stopCount` entries for each number of rides
    // from 0 to `maxRides`.
    /// The earliest arrival by vehicle at each stop.
    private let arrival: UnsafeMutablePointer<Int32>
    /// The earliest a vehicle can be boarded at each stop: after setting off,
    /// or after getting off another, the change buffer and any walk.
    private let ready: UnsafeMutablePointer<Int32>
    private let arrivalFrom: UnsafeMutablePointer<RideLabel>
    private let readyFrom: UnsafeMutablePointer<ChangeLabel>
    /// The earliest arrival at the destination for each number of rides.
    private var best: [Int32]

    /// The journeys found so far, in the order they were found.
    private(set) var journeys: [FoundJourney] = []

    // Working storage, kept between runs.
    private var marked: [Int32] = []
    private var queue: [Int32] = []
    /// The first position to scan for each lane in the queue, or -1.
    private let queuePosition: UnsafeMutablePointer<Int32>
    /// One bit for each stop reached sooner in the round being scanned.
    private let improved: UnsafeMutablePointer<UInt64>
    private var touchedReady: [Int32] = []
    private let isTouchedReady: UnsafeMutablePointer<Bool>
    private var touchedArrival: [Int32] = []
    private let isTouchedArrival: UnsafeMutablePointer<Bool>

    /// Later than any real time, and small enough to add a walk to.
    static let never = Int32.max / 4

    /// The ride that reached a stop.
    private struct RideLabel {
        var lane: Int32 = -1
        var trip: Int32 = -1
        var board: Int16 = 0
        var alight: Int16 = 0
        /// How many rides the journey had when this ride was taken.
        var round: Int8 = 0
    }

    /// How a stop became ready for boarding.
    private struct ChangeLabel {
        /// The stop the previous ride ended at. -1 where the journey starts.
        var from: Int32 = -1
        /// The row of labels that ride is in.
        var round: Int8 = 0
        /// Seconds on foot: from the previous ride, or from the origin.
        var walk: Int32 = 0
    }

    init(network: JourneyNetwork, day: JourneyDay, origins: JourneyEnds, originLanes: JourneyOriginLanes, targets: JourneyEnds, maxRides: Int) {
        self.network = network
        self.day = day
        self.origins = origins
        self.originLanes = originLanes
        self.targets = targets
        self.maxRides = maxRides
        stopCount = network.stopCount

        func memory<T>(_ count: Int, of value: T) -> UnsafeMutablePointer<T> {
            let pointer = UnsafeMutablePointer<T>.allocate(capacity: max(count, 1))
            pointer.initialize(repeating: value, count: max(count, 1))
            return pointer
        }
        let labels = (maxRides + 1) * stopCount
        egress = memory(stopCount, of: -1)
        arrival = memory(labels, of: Self.never)
        ready = memory(labels, of: Self.never)
        arrivalFrom = memory(labels, of: RideLabel())
        readyFrom = memory(labels, of: ChangeLabel())
        best = [Int32](repeating: Self.never, count: maxRides + 1)
        queuePosition = memory(day.laneCount, of: -1)
        improved = memory((stopCount + 63) / 64, of: 0)
        isTouchedReady = memory(stopCount, of: false)
        isTouchedArrival = memory(stopCount, of: false)

        for (slot, stop) in targets.stops.enumerated() {
            egress[Int(stop)] = targets.walk[slot]
        }
    }

    deinit {
        // Every element is a plain value, so there is nothing to tear down.
        egress.deallocate()
        arrival.deallocate()
        ready.deallocate()
        arrivalFrom.deallocate()
        readyFrom.deallocate()
        queuePosition.deallocate()
        improved.deallocate()
        isTouchedReady.deallocate()
        isTouchedArrival.deallocate()
    }

    /// The earliest arrival at the destination found so far, for journeys of
    /// at most 0, 1, ... `maxRides` rides.
    var earliest: [Int32] {
        var least = Self.never
        return best.map { arrival in
            least = min(least, arrival)
            return least
        }
    }

    /// Tells a search that has not run yet which arrivals are already known,
    /// so that it follows only what beats them. `earliest` then says whether
    /// anything did.
    func startKnowing(earliest known: [Int32]) {
        precondition(!hasRun && known.count == best.count)
        best = known
    }

    /// Hands over the journeys found so far and starts a new list.
    func takeJourneys() -> [FoundJourney] {
        defer { journeys = [] }
        return journeys
    }

    /// Searches for journeys that set off at `time`. Call with later times
    /// first.
    ///
    /// - Parameter lanes: the lanes with a trip that leaves the origin at
    ///   `time` (walking time taken off), when the caller runs every such
    ///   time in turn. Only they can be boarded on a trip that the run before
    ///   could not, so only they are scanned for the first ride. The first
    ///   run of a search scans every lane through the origin whatever is
    ///   passed.
    func run(from time: Int32, lanes: ArraySlice<Int32>? = nil) {
        let changeBuffer = Int32(JourneyOptions.changeBufferSeconds)
        let stopCount = stopCount
        let arrival = arrival
        let ready = ready
        let arrivalFrom = arrivalFrom
        let readyFrom = readyFrom
        let egress = egress
        let queuePosition = queuePosition
        let improved = improved
        let patternOffset = network.patternOffset
        let patternStop = network.patternStop
        let patternRules = network.patternRules
        let timingArrival = network.timingArrival
        let timingDeparture = network.timingDeparture
        let linkOffset = network.linkOffset
        let linkStop = network.linkStop
        let linkSeconds = network.linkSeconds
        let tripStart = day.tripStart
        let tripTiming = day.tripTiming
        let laneOffset = day.laneOffset
        let lanePattern = day.lanePattern
        let stopOffset = day.stopOffset
        let stopLane = day.stopLane
        let stopPosition = day.stopPosition
        // The lists are worked on here and handed back at the end.
        var marked: [Int32] = []
        var queue: [Int32] = []
        swap(&marked, &self.marked)
        swap(&queue, &self.queue)

        // Each run is earlier than the last, so every origin stop is ready
        // sooner than it was.
        marked.removeAll(keepingCapacity: true)
        for (slot, stop) in origins.stops.enumerated() {
            let s = Int(stop)
            let start = time + origins.walk[slot]
            precondition(start < ready[s], "runs must go from later to earlier")
            ready[s] = start
            readyFrom[s] = ChangeLabel(from: -1, round: 0, walk: origins.walk[slot])
            marked.append(stop)
            touchReady(s)
        }
        let firstRides = hasRun ? lanes ?? originLanes.lanes[...] : originLanes.lanes[...]
        hasRun = true

        var found: [(round: Int, stop: Int)] = []
        for round in 1...maxRides {
            if marked.isEmpty { break }
            let previous = (round - 1) * stopCount
            let current = round * stopCount

            // What can be done with fewer rides can be done with more.
            for stop in touchedReady {
                let s = Int(stop)
                if ready[previous + s] < ready[current + s] {
                    ready[current + s] = ready[previous + s]
                    readyFrom[current + s] = readyFrom[previous + s]
                }
            }
            for stop in touchedArrival {
                let s = Int(stop)
                if arrival[previous + s] < arrival[current + s] {
                    arrival[current + s] = arrival[previous + s]
                    arrivalFrom[current + s] = arrivalFrom[previous + s]
                }
            }
            if best[round - 1] < best[round] { best[round] = best[round - 1] }
            // Nothing that arrives later than this is worth following.
            var bound = best[round]

            // The lanes through the stops that just became ready, each from
            // its earliest such stop.
            queue.removeAll(keepingCapacity: true)
            if round == 1 {
                // The origin's stops: always the same lanes, in the same order.
                for lane in firstRides {
                    queue.append(lane)
                    queuePosition[Int(lane)] = originLanes.position[Int(lane)]
                }
            } else {
                for stop in marked {
                    for call in Int(stopOffset[Int(stop)])..<Int(stopOffset[Int(stop) + 1]) {
                        let lane = Int(stopLane[call])
                        let position = stopPosition[call]
                        if queuePosition[lane] < 0 {
                            queue.append(Int32(lane))
                            queuePosition[lane] = position
                        } else if position < queuePosition[lane] {
                            queuePosition[lane] = position
                        }
                    }
                }
            }

            var hit = -1
            // The span of `improved` that has a bit set.
            var lowWord = Int.max
            var highWord = -1
            for laneNumber in queue {
                let lane = Int(laneNumber)
                let first = Int(queuePosition[lane])
                queuePosition[lane] = -1
                let pattern = Int(lanePattern[lane])
                let base = Int(patternOffset[pattern])
                let count = Int(patternOffset[pattern + 1]) - base
                let firstTrip = Int(laneOffset[lane])
                let endTrip = Int(laneOffset[lane + 1])

                // The trip being ridden along the lane, if any.
                var trip = -1
                var start: Int32 = 0
                var timing = 0
                var boarded = -1
                for position in first..<count {
                    let s = Int(patternStop[base + position])
                    let rules = patternRules[base + position]
                    if trip >= 0 {
                        let arrives = start + timingArrival[timing + position]
                        if arrives < arrival[current + s], arrives < bound, rules & JourneyNetwork.canAlight != 0 {
                            arrival[current + s] = arrives
                            arrivalFrom[current + s] = RideLabel(
                                lane: laneNumber, trip: Int32(trip), board: Int16(boarded), alight: Int16(position), round: Int8(round))
                            improved[s >> 6] |= 1 << UInt64(s & 63)
                            lowWord = min(lowWord, s >> 6)
                            highWord = max(highWord, s >> 6)
                            let walk = egress[s]
                            if walk >= 0, arrives + walk < bound {
                                bound = arrives + walk
                                hit = s
                            }
                        }
                    }
                    // Board here if that catches an earlier trip.
                    let readyAt = ready[previous + s]
                    guard readyAt < bound, rules & JourneyNetwork.canBoard != 0 else { continue }
                    if trip < 0 {
                        var low = firstTrip
                        var high = endTrip
                        while low < high {
                            let middle = (low + high) >> 1
                            if tripStart[middle] + timingDeparture[Int(tripTiming[middle]) + position] < readyAt { low = middle + 1 } else { high = middle }
                        }
                        guard low < endTrip else { continue }
                        trip = low
                    } else if readyAt <= start + timingDeparture[timing + position] {
                        var earlier = trip
                        while earlier > firstTrip, tripStart[earlier - 1] + timingDeparture[Int(tripTiming[earlier - 1]) + position] >= readyAt {
                            earlier -= 1
                        }
                        guard earlier != trip else { continue }
                        trip = earlier
                    } else {
                        continue
                    }
                    start = tripStart[trip]
                    timing = Int(tripTiming[trip])
                    boarded = position
                }
            }

            if hit >= 0 {
                best[round] = bound
                found.append((round, hit))
            }

            // Changes: wait at the stop, or walk one link. In order of stop,
            // so that equal choices always fall the same way.
            marked.removeAll(keepingCapacity: true)
            guard lowWord <= highWord else { continue }
            for word in lowWord...highWord {
                var bits = improved[word]
                improved[word] = 0
                while bits != 0 {
                    let s = word * 64 + bits.trailingZeroBitCount
                    bits &= bits - 1
                    touchArrival(s)
                    let arrives = arrival[current + s]
                    // Too late to lead anywhere better.
                    if arrives >= bound { continue }
                    if arrives + changeBuffer < ready[current + s] {
                        ready[current + s] = arrives + changeBuffer
                        readyFrom[current + s] = ChangeLabel(from: Int32(s), round: Int8(round), walk: 0)
                        marked.append(Int32(s))
                        touchReady(s)
                    }
                    for entry in Int(linkOffset[s])..<Int(linkOffset[s + 1]) {
                        let other = Int(linkStop[entry])
                        let walk = linkSeconds[entry]
                        guard arrives + walk + changeBuffer < ready[current + other] else { continue }
                        ready[current + other] = arrives + walk + changeBuffer
                        readyFrom[current + other] = ChangeLabel(from: Int32(s), round: Int8(round), walk: walk)
                        marked.append(Int32(other))
                        touchReady(other)
                    }
                }
            }
        }

        for stop in touchedReady { isTouchedReady[Int(stop)] = false }
        touchedReady.removeAll(keepingCapacity: true)
        for stop in touchedArrival { isTouchedArrival[Int(stop)] = false }
        touchedArrival.removeAll(keepingCapacity: true)
        swap(&marked, &self.marked)
        swap(&queue, &self.queue)

        for (round, stop) in found {
            journeys.append(journey(round: round, endingAt: stop))
        }
    }

    private func touchReady(_ stop: Int) {
        guard !isTouchedReady[stop] else { return }
        isTouchedReady[stop] = true
        touchedReady.append(Int32(stop))
    }

    private func touchArrival(_ stop: Int) {
        guard !isTouchedArrival[stop] else { return }
        isTouchedArrival[stop] = true
        touchedArrival.append(Int32(stop))
    }

    /// Follows the labels back from the destination to the origin.
    private func journey(round: Int, endingAt stop: Int) -> FoundJourney {
        var legs: [FoundLeg] = []
        var round = round
        var stop = stop
        var rides = 0
        var walked: Int32 = 0
        var departure: Int32 = 0

        let reached = arrival[round * stopCount + stop]
        let targetSlot = targets.slot(of: Int32(stop)) ?? 0
        let end = reached + targets.walk[targetSlot]
        if targets.own[targetSlot] != Int32(stop) {
            legs.append(.walk(FoundWalk(from: Int32(stop), to: targets.own[targetSlot], metres: targets.metres[targetSlot], start: reached, end: end)))
            walked += targets.walk[targetSlot]
        }

        while true {
            let label = arrivalFrom[round * stopCount + stop]
            let lane = Int(label.lane)
            let trip = Int(label.trip)
            let boardStop = network.patternStop[Int(network.patternOffset[Int(day.lanePattern[lane])]) + Int(label.board)]
            let leaves = day.tripStart[trip] + network.timingDeparture[Int(day.tripTiming[trip]) + Int(label.board)]
            let arrives = day.tripStart[trip] + network.timingArrival[Int(day.tripTiming[trip]) + Int(label.alight)]
            legs.append(.ride(FoundRide(lane: lane, trip: trip, board: Int(label.board), alight: Int(label.alight), departure: leaves, arrival: arrives)))
            rides += 1

            let change = readyFrom[(Int(label.round) - 1) * stopCount + Int(boardStop)]
            if change.from < 0 {
                // The journey starts here, perhaps after a walk from the origin.
                let slot = origins.slot(of: boardStop) ?? 0
                if origins.own[slot] != boardStop {
                    legs.append(
                        .walk(FoundWalk(from: origins.own[slot], to: boardStop, metres: origins.metres[slot], start: leaves - change.walk, end: leaves)))
                    walked += change.walk
                }
                departure = leaves - change.walk
                break
            }
            if change.from != boardStop {
                let from = arrival[Int(change.round) * stopCount + Int(change.from)]
                let metres = Int32(network.linkMetres(from: Int(change.from), to: Int(boardStop)) ?? 0)
                legs.append(.walk(FoundWalk(from: change.from, to: boardStop, metres: metres, start: from, end: from + change.walk)))
                walked += change.walk
            }
            stop = Int(change.from)
            round = Int(change.round)
        }
        legs.reverse()
        return FoundJourney(legs: legs, departure: departure, arrival: end, rides: rides, walk: walked)
    }
}
