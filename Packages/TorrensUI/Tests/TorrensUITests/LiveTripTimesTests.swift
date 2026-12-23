import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// Matching the live feed's list for a trip to every stop the trip calls at.
@Suite struct LiveTripTimesTests {
    private let start = adelaide(2027, 1, 5, 10, 0)

    /// Calls at the given stop ids, ten minutes apart from 10:00.
    private func calls(_ stops: [Int]) -> [StopCall] {
        stops.enumerated().map { index, stop in
            let time = start.addingTimeInterval(Double(index) * 600)
            return StopCall(sequence: index, stop: StopRef(id: stop, name: "Stop \(stop)"), arrival: time, departure: time)
        }
    }

    /// A feed entry with an arrival so many minutes after 10:00. The feed's
    /// own sequence numbers are nothing like the timetable's.
    private func entry(_ stop: Int, arrivesAfter minutes: Double, sequence: Int = 40) -> LiveStopTime {
        LiveStopTime(sequence: sequence, stopID: stop, arrival: start.addingTimeInterval(minutes * 60))
    }

    private func time(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    @Test func matchesTheStopsStillToComeInOrder() {
        // Five stops; the vehicle has left the first two.
        let calls = calls([1, 2, 3, 4, 5])
        let feed = [entry(3, arrivesAfter: 22, sequence: 7), entry(4, arrivesAfter: 33, sequence: 8), entry(5, arrivesAfter: 41, sequence: 9)]

        let times = LiveTripTimes(stopTimes: feed, calls: calls)

        #expect(times.expected == [2: time(22), 3: time(33), 4: time(41)])
        #expect(times.nextSequence == 2)
        #expect(!times.isEmpty)
    }

    @Test func aServiceNotYetStartedHasEveryStop() {
        let calls = calls([1, 2, 3])
        let feed = [entry(1, arrivesAfter: 1), entry(2, arrivesAfter: 11), entry(3, arrivesAfter: 21)]

        let times = LiveTripTimes(stopTimes: feed, calls: calls)

        #expect(times.expected == [0: time(1), 1: time(11), 2: time(21)])
        #expect(times.nextSequence == 0)
    }

    @Test func aLoopGivesEachCallItsOwnTime() {
        // The service leaves stop 1, loops back through it and stop 2, then
        // ends at stop 3.
        let calls = calls([1, 2, 1, 2, 3])

        // Before it starts: five entries, one for each call.
        let whole = [
            entry(1, arrivesAfter: 1), entry(2, arrivesAfter: 12), entry(1, arrivesAfter: 23), entry(2, arrivesAfter: 34), entry(3, arrivesAfter: 45),
        ]
        #expect(LiveTripTimes(stopTimes: whole, calls: calls).expected == [0: time(1), 1: time(12), 2: time(23), 3: time(34), 4: time(45)])

        // After the first two stops: the entries for stops 1 and 2 are for
        // the second time round, not the first.
        let rest = [entry(1, arrivesAfter: 23), entry(2, arrivesAfter: 34), entry(3, arrivesAfter: 45)]
        let later = LiveTripTimes(stopTimes: rest, calls: calls)
        #expect(later.expected == [2: time(23), 3: time(34), 4: time(45)])
        #expect(later.nextSequence == 2)

        // After the first stop only: stop 2 twice, stop 1 once.
        let most = [entry(2, arrivesAfter: 12), entry(1, arrivesAfter: 23), entry(2, arrivesAfter: 34), entry(3, arrivesAfter: 45)]
        #expect(LiveTripTimes(stopTimes: most, calls: calls).expected == [1: time(12), 2: time(23), 3: time(34), 4: time(45)])
    }

    @Test func aStopTheFeedSkipsHasNoTime() {
        let calls = calls([1, 2, 3, 4, 5])
        let feed = [entry(2, arrivesAfter: 12), entry(4, arrivesAfter: 32), entry(5, arrivesAfter: 42)]

        let times = LiveTripTimes(stopTimes: feed, calls: calls)

        #expect(times.expected == [1: time(12), 3: time(32), 4: time(42)])
        #expect(times.expected[2] == nil)
        #expect(times.nextSequence == 1)
    }

    @Test func aStopTheServiceDoesNotCallAtIsSkipped() {
        let calls = calls([1, 2, 3])
        let feed = [entry(2, arrivesAfter: 12), entry(99, arrivesAfter: 15), entry(3, arrivesAfter: 22)]

        #expect(LiveTripTimes(stopTimes: feed, calls: calls).expected == [1: time(12), 2: time(22)])
    }

    @Test func aDepartureStandsInWhenThereIsNoArrival() {
        let calls = calls([1, 2, 3])
        let feed = [
            LiveStopTime(sequence: 1, stopID: 1, departure: time(2)),
            // Both: the arrival is the one shown.
            LiveStopTime(sequence: 2, stopID: 2, arrival: time(12), departure: time(13)),
            // Neither: the stop is on the list but has no time.
            LiveStopTime(sequence: 3, stopID: 3),
        ]

        let times = LiveTripTimes(stopTimes: feed, calls: calls)

        #expect(times.expected == [0: time(2), 1: time(12)])
        #expect(times.nextSequence == 0)
    }

    @Test func aTimeMoreThanSixHoursFromTheTimetableIsAnotherDaysRun() {
        let calls = calls([1, 2, 3])
        #expect(LivePredictions.largestDeviation == 6 * 3600)

        // Exactly six hours late still counts; a second more does not.
        let feed = [entry(2, arrivesAfter: 10 + 360), LiveStopTime(sequence: 3, stopID: 3, arrival: time(20 + 360).addingTimeInterval(1))]
        let times = LiveTripTimes(stopTimes: feed, calls: calls)
        #expect(times.expected == [1: time(370)])

        // Tomorrow's run of the same trip id: nothing is usable.
        let tomorrow = [entry(1, arrivesAfter: 24 * 60), entry(2, arrivesAfter: 24 * 60 + 10), entry(3, arrivesAfter: 24 * 60 + 20)]
        let none = LiveTripTimes(stopTimes: tomorrow, calls: calls)
        #expect(none.isEmpty)
        #expect(none.nextSequence == nil)
        // Early counts the same way.
        #expect(LiveTripTimes(stopTimes: [entry(3, arrivesAfter: 20 - 361)], calls: calls).isEmpty)
    }

    @Test func nothingToMatchGivesNothing() {
        #expect(LiveTripTimes(stopTimes: [], calls: calls([1, 2])) == LiveTripTimes())
        #expect(LiveTripTimes(stopTimes: [entry(1, arrivesAfter: 1)], calls: []).isEmpty)
        #expect(LiveTripTimes().nextSequence == nil)
    }
}
