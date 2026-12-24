import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// What live times change about a journey, and how a row says it.
@Suite struct LiveJourneyTests {
    // 10:02 on Tuesday 5 January 2027.
    private let now = adelaide(2027, 1, 5, 10, 2)
    private let start = adelaide(2027, 1, 5, 10, 15)

    private func clock(_ hour: Int, _ minute: Int) -> String {
        TimeText.clock(adelaide(2027, 1, 5, hour, minute), locale: australia)
    }

    /// The journey with some of its rides running late, by position among
    /// the rides.
    private func live(_ journey: Journey, late: [Int: LiveRideTimes]) -> JourneyLive {
        let rides = journey.rides
        return JourneyLive(journey) { ride in rides.firstIndex(of: ride).flatMap { late[$0] } }
    }

    private func arrival(of ride: Departure, at time: Date) -> LiveRideTimes {
        LiveRideTimes(arrival: LiveTime(time: time, scheduled: ride.arrival))
    }

    // MARK: Times

    @Test func withoutLiveTimesAJourneyIsTheTimetables() {
        let journey = JourneyFixtures.direct(at: start)
        let live = JourneyLive(journey) { _ in nil }

        #expect(live == JourneyLive())
        #expect(live.departure(of: journey) == journey.departure)
        #expect(live.arrival(of: journey) == journey.arrival)
        #expect(live.lastChance(for: journey) == journey.departure)
        #expect(live.line == nil)
        #expect(!live.isAtRisk)
        #expect(!live.isLate)
    }

    @Test func aDirectServiceRunningLate() {
        let journey = JourneyFixtures.direct(at: start)
        let live = live(journey, late: [0: LiveFixtures.times(for: journey.rides[0], late: 120)])

        #expect(live.departure == LiveTime(time: adelaide(2027, 1, 5, 10, 17), scheduled: start))
        #expect(live.arrival == LiveTime(time: adelaide(2027, 1, 5, 10, 37), scheduled: adelaide(2027, 1, 5, 10, 35)))
        #expect(live.departure(of: journey) == adelaide(2027, 1, 5, 10, 17))
        #expect(live.arrival(of: journey) == adelaide(2027, 1, 5, 10, 37))
        #expect(live.line == "Live · 2 min late")
        #expect(live.isLate)
        // The countdown counts to the live time.
        #expect(TimeText.countdown(to: live.departure(of: journey), now: now) == "in 15 min")
        #expect(TimeText.countdown(to: journey.departure, now: now) == "in 13 min")
    }

    @Test func theFirstRidesDepartureAndTheLastRidesArrival() {
        // Bus 10:15 to 10:35, walk, train 10:45 to 11:05.
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let bus = journey.rides[0]
        let train = journey.rides[1]
        let live = live(journey, late: [0: LiveFixtures.times(for: bus, late: 60), 1: LiveFixtures.times(for: train, late: 240)])

        #expect(live.departure(of: journey) == adelaide(2027, 1, 5, 10, 16))
        #expect(live.arrival(of: journey) == adelaide(2027, 1, 5, 11, 9))
        #expect(live.departure?.minutesLate == 1)
        #expect(live.arrival?.minutesLate == 4)
        #expect(live.line == "Live · 1 min late · arrives 4 min late")
    }

    @Test func onlyTheFirstRideIsLive() {
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let live = live(journey, late: [0: LiveFixtures.times(for: journey.rides[0], late: 0)])

        #expect(live.departure?.time == start)
        #expect(live.arrival == nil)
        // The train's arrival stays the timetable's.
        #expect(live.arrival(of: journey) == adelaide(2027, 1, 5, 11, 5))
        #expect(live.line == "Live · On time")
        #expect(!live.isLate)
    }

    @Test func onlyAnArrivalIsLive() {
        // Under way: the feed has only the stop still to come.
        let journey = JourneyFixtures.direct(at: start)
        let live = live(journey, late: [0: arrival(of: journey.rides[0], at: adelaide(2027, 1, 5, 10, 38))])

        #expect(live.departure == nil)
        #expect(live.departure(of: journey) == start)
        #expect(live.arrival(of: journey) == adelaide(2027, 1, 5, 10, 38))
        #expect(live.line == "Live · arrives 3 min late")
        #expect(live.isLate)
    }

    @Test func aDepartureOnTimeAndAnArrivalEarly() {
        let journey = JourneyFixtures.direct(at: start)
        let ride = journey.rides[0]
        let times = LiveRideTimes(
            departure: LiveTime(time: start.addingTimeInterval(30), scheduled: start),
            arrival: LiveTime(time: ride.arrival.addingTimeInterval(-90), scheduled: ride.arrival))
        let live = live(journey, late: [0: times])

        #expect(live.line == "Live · On time · arrives 1 min early")
        #expect(!live.isLate)
    }

    @Test func aJourneyThatStartsOrEndsOnFootMovesWithItsRide() {
        // Walk 10:42:30 to 10:45, then the 10:45 train.
        let journey = JourneyFixtures.walkThenTrain(trainAt: adelaide(2027, 1, 5, 10, 45))
        let live = live(journey, late: [0: LiveFixtures.times(for: journey.rides[0], late: 180)])

        // Set off three minutes later too.
        #expect(live.departure == LiveTime(time: adelaide(2027, 1, 5, 10, 45, 30), scheduled: adelaide(2027, 1, 5, 10, 42, 30)))
        #expect(live.departure?.minutesLate == 3)
        #expect(live.arrival(of: journey) == adelaide(2027, 1, 5, 11, 8))

        // A ride, then a walk to the destination.
        let ride = departure(at: start)
        let walk = Walk(
            from: ride.alightStop, to: JourneyFixtures.stop(PreviewTimetable.interchange), metres: 150, start: ride.arrival, end: ride.arrival + 150)
        let onFoot = Journey(legs: [.ride(ride), .walk(walk)])
        let late = self.live(onFoot, late: [0: LiveFixtures.times(for: ride, late: 120)])
        #expect(late.arrival == LiveTime(time: adelaide(2027, 1, 5, 10, 39, 30), scheduled: adelaide(2027, 1, 5, 10, 37, 30)))
    }

    @Test func aLateJourneyCanBeStartedUntilItsLiveDeparture() {
        let journey = JourneyFixtures.direct(at: start)
        let ride = journey.rides[0]

        let late = live(journey, late: [0: LiveFixtures.times(for: ride, late: 120)])
        #expect(late.lastChance(for: journey) == adelaide(2027, 1, 5, 10, 17))

        // Running early does not take the journey off the board early.
        let early = live(journey, late: [0: LiveFixtures.times(for: ride, late: -120)])
        #expect(early.departure(of: journey) == adelaide(2027, 1, 5, 10, 13))
        #expect(early.lastChance(for: journey) == start)
    }

    // MARK: Connections

    @Test func aChangeAtOneStopIsSafeWithTheBufferToTheSecond() {
        // City to Midway 10:15 to 10:25, then Midway to Hilltop at 10:30.
        let journey = JourneyFixtures.trainChangeTrain(at: start)
        let first = journey.rides[0]
        #expect(JourneyOptions.changeBufferSeconds == 120)

        // In at 10:27:59: two minutes and a second before the next train.
        let safeByASecond = live(journey, late: [0: arrival(of: first, at: adelaide(2027, 1, 5, 10, 27, 59))])
        #expect(!safeByASecond.isAtRisk)
        // In at 10:28:00: exactly the two minutes a change needs.
        let justSafe = live(journey, late: [0: arrival(of: first, at: adelaide(2027, 1, 5, 10, 28))])
        #expect(justSafe.changesAtRisk.isEmpty)
        // In at 10:28:01: a second short.
        let atRisk = live(journey, late: [0: arrival(of: first, at: adelaide(2027, 1, 5, 10, 28, 1))])
        #expect(atRisk.isAtRisk)
        // The ride that would be missed, by its position in the journey.
        #expect(atRisk.changesAtRisk == [1])
    }

    @Test func aChangeWithAWalkCountsTheWalk() {
        // Bus in at 10:35, a 150-second walk, train at 10:45.
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let bus = journey.rides[0]

        // In at 10:40:30: the walk and the buffer end as the train leaves.
        let safe = live(journey, late: [0: arrival(of: bus, at: adelaide(2027, 1, 5, 10, 40, 30))])
        #expect(!safe.isAtRisk)
        let atRisk = live(journey, late: [0: arrival(of: bus, at: adelaide(2027, 1, 5, 10, 40, 31))])
        #expect(atRisk.changesAtRisk == [2])
    }

    @Test func theNextRidesLiveDepartureCountsWhenThereIsOne() {
        let journey = JourneyFixtures.trainChangeTrain(at: start)
        let first = journey.rides[0]
        let second = journey.rides[1]
        let lateIn = arrival(of: first, at: adelaide(2027, 1, 5, 10, 29))

        // Against the timetabled 10:30 the change is at risk.
        #expect(live(journey, late: [0: lateIn]).isAtRisk)
        // The next train is running a minute late itself: the change holds.
        let waits = live(journey, late: [0: lateIn, 1: LiveFixtures.times(for: second, late: 60)])
        #expect(!waits.isAtRisk)
        // The next train leaves early: a change the timetable allows is at risk.
        let onTime = arrival(of: first, at: first.arrival)
        #expect(!live(journey, late: [0: onTime]).isAtRisk)
        let leavesEarly = live(journey, late: [0: onTime, 1: LiveFixtures.times(for: second, late: -240)])
        #expect(leavesEarly.isAtRisk)
    }

    @Test func withoutALiveArrivalNoChangeIsAtRisk() {
        let journey = JourneyFixtures.trainChangeTrain(at: start)
        // Only the second train is live, and early: nothing says when the
        // first one gets in.
        let live = live(journey, late: [1: LiveFixtures.times(for: journey.rides[1], late: -240)])

        #expect(!live.isAtRisk)
    }

    // MARK: What a row says

    @Test func aRowSaysLiveTimesAndHowLate() {
        let journey = JourneyFixtures.direct(at: start)
        let live = live(journey, late: [0: LiveFixtures.times(for: journey.rides[0], late: 120)])

        #expect(
            JourneySummary(journey).spoken(now: now, live: live, locale: australia)
                == "Train HILL to Hilltop Station, leaves in 15 minutes, \(clock(10, 17)), live, 2 minutes late, arrives \(clock(10, 37)), live, 2 minutes late, Direct, takes 20 minutes, Board at 1 North Tce, City"
        )
    }

    @Test func aRowWithNoLiveTimesSaysWhatItAlwaysSaid() {
        let journey = JourneyFixtures.direct(at: start)
        let summary = JourneySummary(journey)

        #expect(summary.spoken(now: now, live: JourneyLive(), locale: australia) == summary.spoken(now: now, locale: australia))
        #expect(!summary.spoken(now: now, locale: australia).contains("live"))
    }

    @Test func aRowSaysOnlyTheLiveTimeItHas() {
        let journey = JourneyFixtures.direct(at: start)
        let live = live(journey, late: [0: arrival(of: journey.rides[0], at: adelaide(2027, 1, 5, 10, 35, 20))])

        #expect(
            JourneySummary(journey).spoken(now: now, live: live, locale: australia)
                == "Train HILL to Hilltop Station, leaves in 13 minutes, \(clock(10, 15)), arrives \(clock(10, 35)), live, on time, Direct, takes 20 minutes, Board at 1 North Tce, City"
        )
    }

    @Test func aRowSaysThatAConnectionIsAtRisk() {
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let bus = journey.rides[0]
        let times = LiveRideTimes(
            departure: LiveTime(time: adelaide(2027, 1, 5, 10, 22), scheduled: bus.departure),
            arrival: LiveTime(time: adelaide(2027, 1, 5, 10, 42), scheduled: bus.arrival))
        let live = live(journey, late: [0: times])

        #expect(live.isAtRisk)
        #expect(
            JourneySummary(journey).spoken(now: now, live: live, locale: australia)
                == "Bus B1, then walk 150 metres, then Train HILL, leaves in 20 minutes, \(clock(10, 22)), live, 7 minutes late, arrives \(clock(11, 5)), connection at risk, 1 change, takes 43 minutes, Board at 10 King St, City"
        )
    }

    @Test func theLiveLine() {
        let due = start
        func time(late seconds: TimeInterval) -> LiveTime { LiveTime(time: due.addingTimeInterval(seconds), scheduled: due) }

        #expect(LiveText.line(departure: nil, arrival: nil) == nil)
        #expect(LiveText.line(departure: time(late: 0), arrival: nil) == "Live · On time")
        #expect(LiveText.line(departure: time(late: 120), arrival: time(late: 150)) == "Live · 2 min late")
        #expect(LiveText.line(departure: time(late: -60), arrival: time(late: 0)) == "Live · 1 min early · arrives on time")
        #expect(LiveText.line(departure: nil, arrival: time(late: 60)) == "Live · arrives 1 min late")
        #expect(LiveText.spokenClock(due, live: nil, locale: australia) == clock(10, 15))
        #expect(LiveText.spokenClock(due, live: time(late: -60), locale: australia) == "\(clock(10, 14)), live, 1 minute early")
        #expect(LiveText.outdatedNote == "Waiting for the new timetable to show live times")
        #expect(LiveText.connectionAtRisk == "Connection at risk")
    }
}
