import Foundation
import TorrensCore

/// The live feed's stop times for one trip, matched to every stop the trip
/// calls at. `LivePredictions.times(for:)` covers the two ends of a ride;
/// this covers the whole trip.
struct LiveTripTimes: Equatable, Sendable {
    /// When the vehicle is expected at each stop it has still to reach, by
    /// the call's `StopCall.sequence`. A call the feed says nothing usable
    /// about is missing.
    private(set) var expected: [Int: Date] = [:]
    /// The sequence of the next stop the vehicle is expected at: the first
    /// call with a time. `nil` without any live time.
    private(set) var nextSequence: Int?

    init() {}

    /// Matches the feed's list for a trip to the trip's calls.
    ///
    /// The feed numbers stops its own way, so entries are matched by stop
    /// id, keeping the order of both lists. The feed lists the stops still
    /// to come, which is the end of the trip, so matching runs from the last
    /// stop backwards: on a loop that calls at a stop twice, a single entry
    /// for that stop belongs to the later call, and two entries get one call
    /// each. An entry for a stop the trip does not call at is skipped, and a
    /// call the feed leaves out gets no time.
    ///
    /// The feed usually gives an arrival only; a departure stands in when it
    /// is all there is. A time more than `LivePredictions.largestDeviation`
    /// from the call's timetable arrival is another day's run of the same
    /// trip id and is ignored.
    ///
    /// - Parameters:
    ///   - stopTimes: The feed's entries for the trip, in the feed's order.
    ///   - calls: Every stop of the trip, in order.
    init(stopTimes: [LiveStopTime], calls: [StopCall]) {
        var upper = calls.count
        for entry in stopTimes.reversed() {
            guard let index = calls[..<upper].lastIndex(where: { $0.stop.id == entry.stopID }) else { continue }
            upper = index
            let call = calls[index]
            guard let time = entry.arrival ?? entry.departure, abs(time.timeIntervalSince(call.arrival)) <= LivePredictions.largestDeviation else {
                continue
            }
            expected[call.sequence] = time
        }
        nextSequence = calls.first { expected[$0.sequence] != nil }?.sequence
    }

    var isEmpty: Bool { expected.isEmpty }
}
