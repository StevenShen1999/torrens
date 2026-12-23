import Foundation
import TorrensCore

/// The trips that can matter to a search that starts on one Adelaide date:
/// those of the service day before (only the ones still running after
/// midnight), of the day itself and of the two days after. A board looks 30
/// hours ahead, so one that starts in the evening reaches the small hours
/// two days on, and a journey found there can end later that day.
///
/// Every time is in whole seconds after the date's *zero*, "noon minus 12
/// hours" (see `AdelaideCalendar`). Trips of the neighbouring service days are
/// moved by the real distance between the zeros, which is not 86,400 s across
/// a daylight-saving change.
///
/// The trips of a pattern are split into *lanes*. Within a lane no trip
/// overtakes another, so the first trip to leave a stop is also the first to
/// reach every later stop, and the search can pick a trip by its departure
/// alone.
struct JourneyDay: Sendable {
    let date: ServiceDate
    /// The moment the day's times count from.
    let zero: Date
    /// The service days the trips come from. `tripDay` points into it.
    let serviceDays: [ServiceDate]
    /// Seconds from `zero` to the zero of each service day.
    let shifts: [Int32]

    /// The pattern each lane runs along.
    let lanePattern: [Int32]
    /// The trips of lane `l` are entries `laneOffset[l]..<laneOffset[l + 1]`
    /// of the trip arrays, in order of departure.
    let laneOffset: [Int32]
    /// When each trip leaves its first stop.
    let tripStart: [Int32]
    /// Where each trip's offsets start in the network's timing arrays.
    let tripTiming: [Int32]
    let tripID: [Int32]
    /// Which of `serviceDays` each trip belongs to.
    let tripDay: [UInt8]

    /// The calls at stop `s` are entries `stopOffset[s]..<stopOffset[s + 1]` of
    /// `stopLane` and `stopPosition`: a lane, and the position in its pattern.
    let stopOffset: [Int32]
    let stopLane: [Int32]
    let stopPosition: [Int32]

    var laneCount: Int { lanePattern.count }

    /// - Parameter lastDay: the last service day the timetable covers. Later
    ///   days are not searched, as in `SQLiteTimetable.departures`.
    init(network: JourneyNetwork, date: ServiceDate, lastDay: ServiceDate) {
        self.date = date
        let zero = AdelaideCalendar.date(on: date, secondsIntoServiceDay: 0)
        self.zero = zero
        let serviceDays = (-1...2).map { AdelaideCalendar.adding(days: $0, to: date) }.filter { $0 <= lastDay }
        self.serviceDays = serviceDays
        let shifts = serviceDays.map { Int32(AdelaideCalendar.date(on: $0, secondsIntoServiceDay: 0).timeIntervalSince(zero).rounded()) }
        self.shifts = shifts

        // The earliest moment a search on this date can ask about is midnight
        // on the clock. That is the zero, except on the day the clocks go
        // back, when the zero is 01:00 on the clock.
        let midnight = AdelaideCalendar.calendar.date(from: DateComponents(year: date.year, month: date.month, day: date.day)) ?? zero
        let earliest = Int32(midnight.timeIntervalSince(zero).rounded(.down))

        // Trips by pattern, patterns in the order their first trip turns up.
        struct Trip {
            var start: Int32
            var timing: Int32
            var id: Int32
            var day: UInt8
        }
        var patterns: [Int32] = []
        var slot = [Int32](repeating: -1, count: network.patternOffset.count)
        var tripsByPattern: [[Trip]] = []
        for (dayIndex, serviceDay) in serviceDays.enumerated() {
            let shift = shifts[dayIndex]
            for service in network.activeServices(on: serviceDay) {
                for trip in network.serviceTrips[service] ?? 0..<0 {
                    let start = network.tripStart[trip] + shift
                    let timing = network.tripTiming[trip]
                    let lastArrival = network.timingArrival[Int(network.timingOffset[Int(timing) + 1]) - 1]
                    // Over before the date began.
                    if start + lastArrival < earliest { continue }
                    let pattern = Int(network.tripPattern[trip])
                    if slot[pattern] < 0 {
                        slot[pattern] = Int32(patterns.count)
                        patterns.append(Int32(pattern))
                        tripsByPattern.append([])
                    }
                    tripsByPattern[Int(slot[pattern])].append(Trip(start: start, timing: timing, id: network.tripID[trip], day: UInt8(dayIndex)))
                }
            }
        }

        var lanePattern: [Int32] = []
        var laneOffset: [Int32] = [0]
        var tripStart: [Int32] = []
        var tripTiming: [Int32] = []
        var tripID: [Int32] = []
        var tripDay: [UInt8] = []
        for (pattern, var trips) in zip(patterns, tripsByPattern) {
            trips.sort { ($0.start, $0.timing, $0.id, $0.day) < ($1.start, $1.timing, $1.id, $1.day) }
            let length = network.length(ofPattern: Int(pattern))
            // Each trip joins the first lane whose last trip it cannot overtake.
            var lanes: [[Trip]] = []
            for trip in trips {
                let fits = lanes.firstIndex { lane in
                    let last = lane[lane.count - 1]
                    return last.timing == trip.timing
                        || trip.start - last.start >= network.leastGap(from: Int(last.timing), to: Int(trip.timing), stops: length)
                }
                if let fits { lanes[fits].append(trip) } else { lanes.append([trip]) }
            }
            for lane in lanes {
                lanePattern.append(pattern)
                for trip in lane {
                    tripStart.append(trip.start)
                    tripTiming.append(network.timingOffset[Int(trip.timing)])
                    tripID.append(trip.id)
                    tripDay.append(trip.day)
                }
                laneOffset.append(Int32(tripStart.count))
            }
        }
        self.lanePattern = lanePattern
        self.laneOffset = laneOffset
        self.tripStart = tripStart
        self.tripTiming = tripTiming
        self.tripID = tripID
        self.tripDay = tripDay

        // The calls at each stop, in order of lane, then position.
        var stopOffset = [Int32](repeating: 0, count: network.stopCount + 1)
        for pattern in lanePattern {
            for entry in Int(network.patternOffset[Int(pattern)])..<Int(network.patternOffset[Int(pattern) + 1]) {
                stopOffset[Int(network.patternStop[entry]) + 1] += 1
            }
        }
        for stop in 0..<network.stopCount {
            stopOffset[stop + 1] += stopOffset[stop]
        }
        var next = Array(stopOffset.dropLast())
        var stopLane = [Int32](repeating: 0, count: Int(stopOffset[network.stopCount]))
        var stopPosition = stopLane
        for (lane, pattern) in lanePattern.enumerated() {
            let first = Int(network.patternOffset[Int(pattern)])
            for position in 0..<network.length(ofPattern: Int(pattern)) {
                let stop = Int(network.patternStop[first + position])
                stopLane[Int(next[stop])] = Int32(lane)
                stopPosition[Int(next[stop])] = Int32(position)
                next[stop] += 1
            }
        }
        self.stopOffset = stopOffset
        self.stopLane = stopLane
        self.stopPosition = stopPosition
    }

    /// The first trip of `lane` that leaves position `position` of its pattern
    /// at or after `time`, as an index into the trip arrays. The lane's end
    /// (`laneOffset[lane + 1]`) if there is none.
    @inline(__always)
    func firstTrip(ofLane lane: Int, leaving position: Int, notBefore time: Int32, in network: JourneyNetwork) -> Int {
        var low = Int(laneOffset[lane])
        var high = Int(laneOffset[lane + 1])
        while low < high {
            let middle = (low + high) >> 1
            if tripStart[middle] + network.timingDeparture[Int(tripTiming[middle]) + position] < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Bytes the arrays hold, for measuring.
    var byteCount: Int {
        (lanePattern.count + laneOffset.count + tripStart.count + tripTiming.count + tripID.count + stopOffset.count + stopLane.count + stopPosition.count)
            * 4 + tripDay.count
    }
}

extension JourneyNetwork {
    /// The least time a trip with timing `second` must start after one with
    /// timing `first` so that it is never ahead of it, arriving or leaving, at
    /// any of the pattern's `stops` stops.
    func leastGap(from first: Int, to second: Int, stops: Int) -> Int32 {
        let a = Int(timingOffset[first])
        let b = Int(timingOffset[second])
        var gap = Int32.min
        for position in 0..<stops {
            gap = max(gap, timingArrival[a + position] - timingArrival[b + position], timingDeparture[a + position] - timingDeparture[b + position])
        }
        return gap
    }
}
