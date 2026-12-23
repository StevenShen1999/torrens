import Foundation
import TorrensCore

@testable import TorrensTimetable

/// A journey as one line of text for each leg, with Adelaide clock times, so
/// that an expectation reads like the worked examples in
/// `Tests/Fixtures/README.md`:
///
///     ride 4001 on 20270104: 301#0 07:20:00 > 305#2 07:30:00
///     walk 129 m: 305 07:30:00 > 204 07:32:09
///
/// `#` is the 0-based position of the stop in the trip. A time on another
/// date than the journey's first leg carries its date.
func legs(_ journey: Journey) -> [String] {
    let first = clockDate(journey.departure)
    func clock(_ date: Date) -> String {
        let parts = AdelaideParts(date)
        let time = String(format: "%02d:%02d:%02d", parts.hour, parts.minute, parts.second)
        return parts.yyyymmdd == first ? time : "\(parts.yyyymmdd) \(time)"
    }
    return journey.legs.map { leg in
        switch leg {
        case .ride(let ride):
            "ride \(ride.tripID) on \(ride.serviceDate.yyyymmdd): \(ride.boardStop.id)#\(ride.boardSequence) \(clock(ride.departure))"
                + " > \(ride.alightStop.id)#\(ride.alightSequence) \(clock(ride.arrival))"
        case .walk(let walk):
            "walk \(walk.metres) m: \(walk.from.id) \(clock(walk.start)) > \(walk.to.id) \(clock(walk.end))"
        }
    }
}

private func clockDate(_ date: Date) -> Int {
    AdelaideParts(date).yyyymmdd
}

/// A moment as the clock in Adelaide shows it, worked out without
/// `AdelaideCalendar`.
private struct AdelaideParts {
    var yyyymmdd: Int
    var hour: Int
    var minute: Int
    var second: Int

    init(_ date: Date) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Adelaide")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        yyyymmdd = parts.year! * 10000 + parts.month! * 100 + parts.day!
        hour = parts.hour!
        minute = parts.minute!
        second = parts.second!
    }
}

extension SQLiteTimetable {
    /// `journeys` with the default options.
    func journeys(from origin: Place, to destination: Place, after: Date, limit: Int, maxChanges: Int = 3) async throws -> [Journey] {
        try await journeys(from: origin, to: destination, options: JourneyOptions(maxChanges: maxChanges), after: after, limit: limit)
    }
}
