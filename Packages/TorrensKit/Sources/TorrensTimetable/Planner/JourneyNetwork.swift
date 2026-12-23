import Foundation
import TorrensCore

/// Everything in a bundle that the journey search needs and that does not
/// depend on the day, read once into flat arrays.
///
/// Stops are numbered by their position in ascending order of stop id (a
/// stop's *index*); patterns and timings keep their bundle ids. Names, routes
/// and headsigns stay in the database: the search works on numbers alone.
struct JourneyNetwork: Sendable {
    /// Stop ids in ascending order.
    let stopIDs: [Int32]
    let stopIsStation: [Bool]
    /// The indexes of each station's platforms, by the station's stop id.
    let children: [Int: [Int32]]

    /// The stops of pattern `p` are `patternStop[patternOffset[p]..<patternOffset[p + 1]]`,
    /// in order of `seq`.
    let patternOffset: [Int32]
    let patternStop: [Int32]
    /// `Self.canBoard` and `Self.canAlight` for each entry of `patternStop`.
    let patternRules: [UInt8]

    /// The offsets of timing `t` start at `timingOffset[t]`, one per stop of
    /// its pattern, in seconds after the trip's first departure.
    let timingOffset: [Int32]
    let timingArrival: [Int32]
    let timingDeparture: [Int32]

    /// Trips, in ascending order of id within each service.
    let tripID: [Int32]
    let tripPattern: [Int32]
    let tripTiming: [Int32]
    let tripStart: [Int32]
    /// Where each service's trips are in the trip arrays, by service id.
    let serviceTrips: [Int: Range<Int>]

    let calendars: [Calendar]
    /// Calendar exceptions by date (YYYYMMDD), then by service id: 1 adds the
    /// service on that date, 2 removes it.
    let exceptions: [Int: [Int: Int]]

    /// The walking links from stop `s` are entries `linkOffset[s]..<linkOffset[s + 1]`
    /// of `linkStop` and `linkMetres`, in ascending order of the other stop.
    let linkOffset: [Int32]
    let linkStop: [Int32]
    let linkMetres: [Int32]
    /// The time each link takes on foot, in seconds.
    let linkSeconds: [Int32]

    static let canBoard: UInt8 = 1
    static let canAlight: UInt8 = 2

    /// One row of the bundle's `service` table.
    struct Calendar: Sendable {
        var service: Int
        var days: Int
        var start: Int
        var end: Int
    }

    var stopCount: Int { stopIDs.count }

    /// How many stops pattern `pattern` has.
    func length(ofPattern pattern: Int) -> Int {
        Int(patternOffset[pattern + 1] - patternOffset[pattern])
    }

    /// The index of the stop with this id, or `nil` if the bundle has none.
    func index(ofStop id: Int) -> Int? {
        var low = 0
        var high = stopIDs.count
        while low < high {
            let middle = (low + high) / 2
            if Int(stopIDs[middle]) < id { low = middle + 1 } else { high = middle }
        }
        return low < stopIDs.count && Int(stopIDs[low]) == id ? low : nil
    }

    /// The stops a place stands for: itself, then its platforms. Stations are
    /// left out, because no service calls at a station itself.
    func stops(ofPlace id: Int) -> [Int32] {
        var stops = index(ofStop: id).map { [Int32($0)] } ?? []
        stops += children[id] ?? []
        return stops.filter { !stopIsStation[Int($0)] }
    }

    /// Seconds it takes to walk a link of this many metres.
    static func walkSeconds(metres: Int32) -> Int32 {
        Int32((Double(metres) * JourneyOptions.walkSecondsPerMetre).rounded(.up))
    }

    /// The length of the link from one stop to another, or `nil` if they are
    /// not linked.
    func linkMetres(from: Int, to: Int) -> Int? {
        for entry in Int(linkOffset[from])..<Int(linkOffset[from + 1]) where Int(linkStop[entry]) == to {
            return Int(linkMetres[entry])
        }
        return nil
    }

    /// The services that run on `date`, in ascending order of id. The same
    /// rule as `SQLiteTimetable.departures`: the calendar's dates and weekday,
    /// less the services an exception removes, plus the ones it adds.
    func activeServices(on date: ServiceDate) -> [Int] {
        let weekday = AdelaideCalendar.weekdayIndex(of: date)
        let changes = exceptions[date.yyyymmdd] ?? [:]
        var active = Set<Int>()
        for calendar in calendars
        where calendar.start <= date.yyyymmdd && calendar.end >= date.yyyymmdd && (calendar.days >> weekday) & 1 == 1 && changes[calendar.service] != 2 {
            active.insert(calendar.service)
        }
        for (service, kind) in changes where kind == 1 {
            active.insert(service)
        }
        return active.sorted()
    }
}

extension JourneyNetwork {
    /// A number from the bundle as the 32 bits the network keeps it in. One
    /// that does not fit is not from a bundle the pipeline wrote.
    private static func small(_ value: Int) throws -> Int32 {
        guard let small = Int32(exactly: value) else { throw TorrensError.corruptBundle("\(value) is out of range") }
        return small
    }

    /// Reads the network from a bundle. Throws `TorrensError.corruptBundle`
    /// when the tables do not fit together.
    init(reading database: SQLiteDatabase) throws {
        // Stops.
        var stopIDs: [Int32] = []
        var stopIsStation: [Bool] = []
        var parents: [Int?] = []
        _ = try database.rows("SELECT id, parent, is_station FROM stop ORDER BY id") { row in
            stopIDs.append(try Self.small(row.int(0)))
            parents.append(row.optionalInt(1))
            stopIsStation.append(row.int(2) != 0)
        }
        var children: [Int: [Int32]] = [:]
        for (index, parent) in parents.enumerated() {
            if let parent { children[parent, default: []].append(Int32(index)) }
        }
        self.stopIDs = stopIDs
        self.stopIsStation = stopIsStation
        self.children = children

        func index(of id: Int) throws -> Int32 {
            var low = 0
            var high = stopIDs.count
            while low < high {
                let middle = (low + high) / 2
                if Int(stopIDs[middle]) < id { low = middle + 1 } else { high = middle }
            }
            guard low < stopIDs.count, Int(stopIDs[low]) == id else { throw TorrensError.corruptBundle("stop \(id) is used but not in the stop table") }
            return Int32(low)
        }

        // Patterns. Rows arrive in order of pattern, then seq.
        var patternOffset: [Int32] = [0]
        var patternStop: [Int32] = []
        var patternRules: [UInt8] = []
        var expectedSeq = 0
        _ = try database.rows("SELECT pattern_id, seq, stop_id, flags FROM pattern_stop ORDER BY pattern_id, seq") { row in
            let pattern = row.int(0)
            guard pattern >= 0 else { throw TorrensError.corruptBundle("pattern \(pattern)") }
            if pattern >= patternOffset.count {
                // `patternOffset` has one more entry than there are patterns so far.
                patternOffset.append(contentsOf: repeatElement(Int32(patternStop.count), count: pattern + 1 - patternOffset.count))
                expectedSeq = 0
            }
            guard pattern == patternOffset.count - 1, row.int(1) == expectedSeq else {
                throw TorrensError.corruptBundle("pattern \(pattern) does not count its stops from 0 without gaps")
            }
            expectedSeq += 1
            let flags = row.int(3)
            patternStop.append(try index(of: row.int(2)))
            patternRules.append((flags & 3 != 1 ? Self.canBoard : 0) | ((flags >> 2) & 3 != 1 ? Self.canAlight : 0))
        }
        patternOffset.append(Int32(patternStop.count))
        self.patternOffset = patternOffset
        self.patternStop = patternStop
        self.patternRules = patternRules

        // Timings.
        var timingOffset: [Int32] = [0]
        var timingArrival: [Int32] = []
        var timingDeparture: [Int32] = []
        _ = try database.rows("SELECT timing_id, arr, dep FROM timing_offset ORDER BY timing_id, seq") { row in
            let timing = row.int(0)
            guard timing >= 0 else { throw TorrensError.corruptBundle("timing \(timing)") }
            if timing >= timingOffset.count {
                timingOffset.append(contentsOf: repeatElement(Int32(timingArrival.count), count: timing + 1 - timingOffset.count))
            }
            timingArrival.append(try Self.small(row.int(1)))
            timingDeparture.append(try Self.small(row.int(2)))
        }
        timingOffset.append(Int32(timingArrival.count))
        self.timingOffset = timingOffset
        self.timingArrival = timingArrival
        self.timingDeparture = timingDeparture

        // Trips, grouped by service.
        var tripID: [Int32] = []
        var tripPattern: [Int32] = []
        var tripTiming: [Int32] = []
        var tripStart: [Int32] = []
        var serviceTrips: [Int: Range<Int>] = [:]
        var service: Int?
        var firstOfService = 0
        _ = try database.rows("SELECT service, id, pattern, timing, start FROM trip ORDER BY service, id") { row in
            if row.int(0) != service {
                if let service { serviceTrips[service] = firstOfService..<tripID.count }
                service = row.int(0)
                firstOfService = tripID.count
            }
            let pattern = row.int(2)
            let timing = row.int(3)
            // A trip's timing has one offset for each stop of its pattern.
            guard pattern >= 0, pattern < patternOffset.count - 1, timing >= 0, timing < timingOffset.count - 1,
                patternOffset[pattern + 1] - patternOffset[pattern] == timingOffset[timing + 1] - timingOffset[timing],
                patternOffset[pattern + 1] > patternOffset[pattern]
            else { throw TorrensError.corruptBundle("trip \(row.int(1)) has a pattern and a timing that do not match") }
            tripID.append(try Self.small(row.int(1)))
            tripPattern.append(Int32(pattern))
            tripTiming.append(Int32(timing))
            tripStart.append(try Self.small(row.int(4)))
        }
        if let service { serviceTrips[service] = firstOfService..<tripID.count }
        self.tripID = tripID
        self.tripPattern = tripPattern
        self.tripTiming = tripTiming
        self.tripStart = tripStart
        self.serviceTrips = serviceTrips

        // Calendars.
        calendars = try database.rows(#"SELECT id, days, start, "end" FROM service ORDER BY id"#) { row in
            Calendar(service: row.int(0), days: row.int(1), start: row.int(2), end: row.int(3))
        }
        var exceptions: [Int: [Int: Int]] = [:]
        _ = try database.rows("SELECT date, service_id, type FROM service_exception") { row in
            exceptions[row.int(0), default: [:]][row.int(1)] = row.int(2)
        }
        self.exceptions = exceptions

        // Walking links.
        var linkOffset = [Int32](repeating: 0, count: stopIDs.count + 1)
        var linkStop: [Int32] = []
        var linkMetres: [Int32] = []
        var linksSoFar = 0
        _ = try database.rows("SELECT from_stop, to_stop, metres FROM link ORDER BY from_stop, to_stop") { row in
            let from = Int(try index(of: row.int(0)))
            // Rows arrive in order of `from`, so every earlier stop is complete.
            while linksSoFar < from {
                linksSoFar += 1
                linkOffset[linksSoFar] = Int32(linkStop.count)
            }
            linkStop.append(try index(of: row.int(1)))
            linkMetres.append(try Self.small(row.int(2)))
        }
        while linksSoFar < stopIDs.count {
            linksSoFar += 1
            linkOffset[linksSoFar] = Int32(linkStop.count)
        }
        self.linkOffset = linkOffset
        self.linkStop = linkStop
        self.linkMetres = linkMetres
        linkSeconds = linkMetres.map(Self.walkSeconds(metres:))
    }

    /// Bytes the arrays hold, for measuring.
    var byteCount: Int {
        let words = [
            stopIDs.count, patternOffset.count, patternStop.count, timingOffset.count, timingArrival.count, timingDeparture.count, tripID.count,
            tripPattern.count, tripTiming.count, tripStart.count, linkOffset.count, linkStop.count, linkMetres.count, linkSeconds.count,
        ]
        let dictionaries =
            children.values.reduce(0) { $0 + $1.count * 4 + 16 } + serviceTrips.count * 24 + exceptions.values.reduce(0) { $0 + $1.count * 16 + 16 }
        return words.reduce(0, +) * 4 + stopIsStation.count + patternRules.count + calendars.count * 32 + dictionaries
    }
}
