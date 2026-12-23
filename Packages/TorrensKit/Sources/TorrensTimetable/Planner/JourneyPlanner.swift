import Foundation
import TorrensCore

/// A journey the planner found, in the bundle's own terms: stop ids, trip ids
/// and moments in time. `SQLiteTimetable` adds the names.
struct PlannedJourney: Sendable {
    var legs: [PlannedLeg]

    var departure: Date { legs.first?.start ?? .distantPast }
    var arrival: Date { legs.last?.end ?? .distantPast }

    /// When it sets off and which services it rides: what tells two
    /// journeys apart.
    var key: String {
        let rides = legs.compactMap { leg -> String? in
            if case .ride(let ride) = leg { "\(ride.serviceDate.yyyymmdd)-\(ride.tripID)-\(ride.boardSequence)-\(ride.alightSequence)" } else { nil }
        }
        return "\(departure.timeIntervalSince1970)|" + rides.joined(separator: "+")
    }
}

enum PlannedLeg: Sendable {
    case ride(PlannedRide)
    case walk(PlannedWalk)

    var start: Date {
        switch self {
        case .ride(let ride): ride.departure
        case .walk(let walk): walk.start
        }
    }

    var end: Date {
        switch self {
        case .ride(let ride): ride.arrival
        case .walk(let walk): walk.end
        }
    }
}

struct PlannedRide: Sendable {
    var tripID: Int
    var serviceDate: ServiceDate
    var departure: Date
    var arrival: Date
    /// Stop ids.
    var boardStop: Int
    var alightStop: Int
    /// 0-based positions in the trip.
    var boardSequence: Int
    var alightSequence: Int
}

struct PlannedWalk: Sendable {
    /// Stop ids.
    var from: Int
    var to: Int
    var metres: Int
    var start: Date
    var end: Date
}

/// The journey planner: finds journeys with changes of vehicle and short
/// walks from a bundle's patterns, timings and walking links.
///
/// It holds the network in memory, read once from the bundle, and the trips
/// of the days asked about most recently. `SQLiteTimetable` keeps one in
/// `journeyPlanner` once it has been built, and is the only thing that calls
/// it, so its actor keeps calls from overlapping.
///
/// The planner is a Swift port of the reference in `tools/journey-reference`,
/// and gives the same journeys. Where the search has equal choices, it takes
/// lanes in the order their patterns first turn up (service days in order,
/// then services and trips by id) and stops in order of id.
final class JourneyPlanner {
    let network: JourneyNetwork
    /// The days searched most recently, the latest last.
    private var days: [JourneyDay] = []

    /// How many days' trips are kept. A board asks about one day again and
    /// again, and about two around midnight. Setting a day up takes a
    /// millisecond or two, so the further days a short list goes on to are
    /// simply set up again.
    static let daysKept = 2
    /// More changes than this are not searched, whatever is asked for.
    static let mostChanges = 9

    init(reading database: SQLiteDatabase) throws {
        network = try JourneyNetwork(reading: database)
    }

    /// The next `limit` journeys from one place to another that set off at or
    /// after `after`, soonest first. `origin` and `destination` are the stop
    /// ids of places; `lastDay` is the last service day the timetable covers.
    ///
    /// One board covers the 30 hours from `after`, and is what the reference
    /// planner lists, row for row. If that leaves the list short, it goes on
    /// with the board that starts where the last one ended, until the list
    /// is full or the days `departures` searches are over: the day of
    /// `after` and the six after it.
    func journeys(from origin: Int, to destination: Int, after: Date, limit: Int, maxChanges: Int, lastDay: ServiceDate) -> [PlannedJourney] {
        guard limit > 0 else { return [] }
        let origins = JourneyEnds(network: network, place: origin, apartFrom: destination)
        let targets = JourneyEnds(network: network, place: destination, apartFrom: origin)
        guard origins.ownCount > 0, targets.ownCount > 0 else { return [] }
        let maxRides = min(max(maxChanges, 0), Self.mostChanges) + 1
        // The day after the last still has that day's trips after midnight.
        let lastDate = AdelaideCalendar.adding(days: 1, to: lastDay)

        var found: [PlannedJourney] = []
        var seen = Set<String>()
        var start = after
        // As far ahead as `departures` looks: its last service day, up to
        // the start of the day after.
        let dayAfter = AdelaideCalendar.adding(days: SQLiteTimetable.searchDays, to: AdelaideCalendar.serviceDate(for: after))
        let end = AdelaideCalendar.date(on: dayAfter, secondsIntoServiceDay: 0)
        while found.count < limit, start < end {
            let date = AdelaideCalendar.serviceDate(for: start)
            if date > lastDate { break }
            let day = day(for: date, lastDay: lastDay)
            let board = JourneyBoard(network: network, day: day, origins: origins, targets: targets, maxRides: maxRides)
            // Timetable times are whole seconds: rounding up keeps out a
            // service that left half a second ago.
            let time = Int32(SQLiteTimetable.wholeSecondsUp(from: day.zero, to: start))
            let boardEnd = min(start.addingTimeInterval(TimeInterval(JourneyRules.horizon)), end)
            let horizon = Int32(boardEnd.timeIntervalSince(start).rounded(.up))
            // Rows the first board found past its end can come up again.
            let wanted = limit - found.count + found.count { $0.departure >= start }
            // A direct service is listed at its first call after `after`,
            // whichever board finds it.
            let asked = Int32(SQLiteTimetable.wholeSecondsUp(from: day.zero, to: after))
            for journey in board.journeys(after: time, limit: wanted, horizon: horizon, listingFrom: asked) where found.count < limit {
                let journey = planned(journey, on: day)
                // A board's last departure times can turn up a journey that
                // sets off after its end. The first board keeps it, as the
                // reference does. A later board leaves it out: the board
                // after it knows what else sets off by then, and after the
                // last board the days searched are over.
                if start != after, journey.departure >= boardEnd { continue }
                if seen.insert(journey.key).inserted { found.append(journey) }
            }
            start = boardEnd
        }
        // Each board's rows are in order. A row the first board found past
        // its end belongs among the next board's.
        return found.enumerated().sorted { a, b in
            (a.element.departure, a.element.arrival, a.offset) < (b.element.departure, b.element.arrival, b.offset)
        }.map(\.element)
    }

    private func day(for date: ServiceDate, lastDay: ServiceDate) -> JourneyDay {
        if let known = days.firstIndex(where: { $0.date == date }) {
            days.append(days.remove(at: known))
        } else {
            days.append(JourneyDay(network: network, date: date, lastDay: lastDay))
            if days.count > Self.daysKept { days.removeFirst() }
        }
        return days[days.count - 1]
    }

    /// Turns the search's indexes and seconds into ids and moments.
    private func planned(_ journey: FoundJourney, on day: JourneyDay) -> PlannedJourney {
        func moment(_ seconds: Int32) -> Date {
            day.zero.addingTimeInterval(TimeInterval(seconds))
        }
        func stopID(_ index: Int32) -> Int {
            Int(network.stopIDs[Int(index)])
        }
        let legs = journey.legs.map { leg -> PlannedLeg in
            switch leg {
            case .walk(let walk):
                return .walk(
                    PlannedWalk(from: stopID(walk.from), to: stopID(walk.to), metres: Int(walk.metres), start: moment(walk.start), end: moment(walk.end)))
            case .ride(let ride):
                let base = Int(network.patternOffset[Int(day.lanePattern[ride.lane])])
                let dayIndex = Int(day.tripDay[ride.trip])
                let serviceDate = day.serviceDays[dayIndex]
                // From the trip's own service day, exactly as `departures` does.
                let shift = day.shifts[dayIndex]
                return .ride(
                    PlannedRide(
                        tripID: Int(day.tripID[ride.trip]), serviceDate: serviceDate,
                        departure: AdelaideCalendar.date(on: serviceDate, secondsIntoServiceDay: Int(ride.departure - shift)),
                        arrival: AdelaideCalendar.date(on: serviceDate, secondsIntoServiceDay: Int(ride.arrival - shift)),
                        boardStop: stopID(network.patternStop[base + ride.board]), alightStop: stopID(network.patternStop[base + ride.alight]),
                        boardSequence: ride.board, alightSequence: ride.alight))
            }
        }
        return PlannedJourney(legs: legs)
    }

    /// Bytes the network and the kept days hold, for measuring.
    var byteCount: Int {
        network.byteCount + days.reduce(0) { $0 + $1.byteCount }
    }
}
