import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// Asking for live times: which rides, how often, and what a screen gets.
@MainActor
@Suite struct LiveTimesModelTests {
    // 10:02 on Tuesday 5 January 2027.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let gate = PollGate()

    private func model(_ rides: [Departure], live: (any LiveQuerying)?, timetable: any TimetableQuerying = PreviewTimetable()) -> LiveTimesModel {
        LiveTimesModel(rides: rides, timetable: timetable, live: live, now: clock.read, pause: gate.pause)
    }

    /// Runs the poll until its first wait, then stops it.
    private func askOnce(_ model: LiveTimesModel) async {
        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        await gate.stop()
        await poll.value
    }

    private var next: Departure { LiveFixtures.ride(1, leaves: adelaide(2027, 1, 5, 10, 15)) }

    // MARK: Which rides

    @Test func asksForRidesLeavingWithinNinetyMinutes() async {
        let soon = LiveFixtures.ride(1, leaves: adelaide(2027, 1, 5, 10, 15))
        let atTheLimit = LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 11, 32))
        let pastTheLimit = LiveFixtures.ride(3, leaves: adelaide(2027, 1, 5, 11, 32, 1))
        let tonight = LiveFixtures.ride(4, leaves: adelaide(2027, 1, 5, 21, 0))
        let live = FakeLive()
        let model = model([soon, atTheLimit, pastTheLimit, tonight], live: live)

        await askOnce(model)

        #expect(LiveTimesModel.lookAhead == 90 * 60)
        #expect(await live.log.predictionRequests == [[1, 2]])
    }

    @Test func asksForARideUnderWayButNotOneThatHasArrived() async {
        // Left at 9:50, due 10:10: on its way at 10:02.
        let underWay = LiveFixtures.ride(1, leaves: adelaide(2027, 1, 5, 9, 50))
        // Arrives this very second: still asked.
        let arriving = LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 9, 42))
        let arrived = LiveFixtures.ride(3, leaves: adelaide(2027, 1, 5, 9, 41, 59))
        let live = FakeLive()
        let model = model([arrived, arriving, underWay], live: live)

        await askOnce(model)

        #expect(await live.log.predictionRequests == [[2, 1]])
    }

    @Test func neverAsksForTomorrowsRunOfATripID() async {
        // Trip ids repeat every service day: the feed's trip 7 is today's run.
        let tomorrow = LiveFixtures.ride(7, leaves: adelaide(2027, 1, 6, 10, 15))
        let live = FakeLive(predictionsByTrip: [7: LiveFixtures.stopTimes(for: tomorrow, late: 120)])
        let model = model([tomorrow], live: live)

        await askOnce(model)

        #expect(await live.log.predictionRequests.isEmpty)
        #expect(model.times(for: tomorrow) == nil)
    }

    @Test func todaysLiveTimesAreNotGivenToTomorrowsRunOfTheSameTrip() async {
        let today = LiveFixtures.ride(7, leaves: adelaide(2027, 1, 5, 10, 15))
        let tomorrow = LiveFixtures.ride(7, leaves: adelaide(2027, 1, 6, 10, 15))
        let live = FakeLive(predictionsByTrip: [7: LiveFixtures.stopTimes(for: today, late: 120)])
        let model = model([today, tomorrow], live: live)

        await askOnce(model)

        // One request for trip 7, on today's account.
        #expect(await live.log.predictionRequests == [[7]])
        #expect(model.times(for: today) == LiveFixtures.times(for: today, late: 120))
        #expect(model.times(for: tomorrow) == nil)
    }

    @Test func aTripOnScreenTwiceIsAskedForOnce() async {
        // The same bus in two journeys, left at different stops.
        let toHilltop = next
        var toMidway = next
        toMidway.alightStop = JourneyFixtures.stop(PreviewTimetable.midway)
        toMidway.arrival = adelaide(2027, 1, 5, 10, 25)
        let stops = [
            LiveStopTime(sequence: 1, stopID: PreviewTimetable.city.id, departure: adelaide(2027, 1, 5, 10, 16)),
            LiveStopTime(sequence: 4, stopID: PreviewTimetable.midway.id, arrival: adelaide(2027, 1, 5, 10, 27)),
            LiveStopTime(sequence: 9, stopID: PreviewTimetable.hilltop.id, arrival: adelaide(2027, 1, 5, 10, 38)),
        ]
        let live = FakeLive(predictionsByTrip: [1: stops])
        let model = model([toHilltop, toMidway], live: live)

        await askOnce(model)

        #expect(await live.log.predictionRequests == [[1]])
        // Each ride gets the time at its own stop.
        #expect(model.times(for: toHilltop)?.arrival?.time == adelaide(2027, 1, 5, 10, 38))
        #expect(model.times(for: toMidway)?.arrival?.time == adelaide(2027, 1, 5, 10, 27))
    }

    @Test func aRideRunningLateIsAskedForUntilItsLiveArrival() async {
        // Due 10:10, running 5 minutes late.
        let ride = LiveFixtures.ride(1, leaves: adelaide(2027, 1, 5, 9, 50))
        let live = FakeLive(predictionsByTrip: [1: LiveFixtures.arrivalOnly(for: ride, late: 300)])
        let model = model([ride], live: live)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.times(for: ride)?.arrival?.time == adelaide(2027, 1, 5, 10, 15))

        // 10:12: past its timetabled arrival, before its live one.
        clock.now = adelaide(2027, 1, 5, 10, 12)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.predictionRequests == [[1], [1]])
        #expect(model.times(for: ride) != nil)

        // 10:16: it has arrived. Nothing more is asked or shown.
        clock.now = adelaide(2027, 1, 5, 10, 16)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(await live.log.predictionRequests.count == 2)
        #expect(model.times(for: ride) == nil)

        await gate.stop()
        await poll.value
    }

    // MARK: When

    @Test func asksAtTheStartAndThenEveryThirtySeconds() async {
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        // One request so far, with the timetable's feed version, and the poll
        // is waiting 30 seconds.
        #expect(await live.predictionRequests == [[1]])
        #expect(await live.feedVersions == [9001])
        #expect(await gate.waits == [.seconds(30)])
        #expect(model.times(for: next) == LiveFixtures.times(for: next, late: 120))

        // The next answer replaces the first.
        await live.set(predictionsByTrip: LiveFixtures.predictions([next], late: 240))
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.predictionRequests == [[1], [1]])
        #expect(model.times(for: next) == LiveFixtures.times(for: next, late: 240))

        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(await live.predictionRequests.count == 3)
        #expect(await gate.waits == [.seconds(30), .seconds(30), .seconds(30)])

        await gate.stop()
        await poll.value
    }

    @Test func stopsWhenItsTaskIsCancelled() async {
        let live = FakeLive()
        let model = model([next], live: live)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        // The screen goes away: SwiftUI cancels the task.
        poll.cancel()
        await gate.tick()
        await poll.value

        #expect(await live.log.predictionRequests.count == 1)
        #expect(await gate.waits.count == 1)
    }

    @Test func stopsWhenTheWaitIsCancelled() async {
        let live = FakeLive()
        let model = model([next], live: live)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        // A cancelled sleep throws.
        await gate.stop()
        await poll.value

        #expect(await live.log.predictionRequests.count == 1)
    }

    @Test func startsAgainWhenTheScreenComesBack() async {
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live)

        let first = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        first.cancel()
        await gate.tick()
        await first.value
        // What it knew stays on screen for the moment the screen was away.
        #expect(model.times(for: next) != nil)

        let second = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.predictionRequests.count == 2)
        second.cancel()
        await gate.tick()
        await second.value
    }

    @Test func comingBackAfterAWhileDropsWhatItKnewBeforeAsking() async {
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live)

        let first = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        first.cancel()
        await gate.tick()
        await first.value
        #expect(model.times(for: next) != nil)

        // Five minutes in the background, and the backend is slow to answer.
        clock.advance(by: 5 * 60)
        await live.hold()
        let second = Task { await model.poll() }
        #expect(await settled { await live.predictionRequests.count == 2 })
        #expect(LiveTimesModel.staleAge == 2 * 60)
        #expect(model.times(for: next) == nil)

        await live.release()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(model.times(for: next) != nil)
        await gate.stop()
        await second.value
    }

    @Test func asksAgainAtOnceWhenTheRidesChange() async {
        let later = LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 10, 30))
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([next, later], late: 120))
        let model = model([next], live: live)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(await live.log.predictionRequests == [[1]])

        // The 10:15 has gone and the list moved on: no waiting for the tick.
        await model.show(rides: [later])
        #expect(await live.log.predictionRequests == [[1], [2]])
        #expect(model.times(for: later) == LiveFixtures.times(for: later, late: 120))
        #expect(model.times(for: next) == nil)

        // The same rides again are not a change.
        await model.show(rides: [later])
        #expect(await live.log.predictionRequests.count == 2)

        // The 30-second pace carries on with the new rides.
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.predictionRequests == [[1], [2], [2]])

        await gate.stop()
        await poll.value
    }

    @Test func newRidesAreNotAskedForWhileTheScreenIsAway() async {
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([], live: live)

        // Not being polled: the rides are kept for when it is.
        await model.show(rides: [next])
        await model.ask()
        #expect(await live.log.predictionRequests.isEmpty)

        await askOnce(model)
        #expect(await live.log.predictionRequests == [[1]])
        #expect(model.times(for: next) != nil)
    }

    @Test func anAnswerForRidesNoLongerOnScreenIsDropped() async {
        let later = LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 10, 30))
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([next, later], late: 120))
        let model = model([next], live: live)

        // The first request is slow; the rides change before it answers.
        await live.hold()
        let poll = Task { await model.poll() }
        #expect(await settled { await live.predictionRequests.count == 1 })
        let change = Task { await model.show(rides: [later]) }
        #expect(await settled { await live.predictionRequests.count == 2 })
        await live.release()
        await change.value
        #expect(await settled { await gate.waits.count == 1 })

        #expect(model.times == [later: LiveFixtures.times(for: later, late: 120)])

        await gate.stop()
        await poll.value
    }

    // MARK: What a ride gets

    @Test func howLateInWholeMinutes() {
        let due = adelaide(2027, 1, 5, 10, 15)
        func late(_ seconds: TimeInterval) -> LiveTime {
            LiveTime(time: due.addingTimeInterval(seconds), scheduled: due)
        }

        // Within 59 seconds either way is on time.
        #expect(late(0).minutesLate == 0)
        #expect(late(59).minutesLate == 0)
        #expect(late(-59).minutesLate == 0)
        #expect(late(59).status == "On time")
        #expect(late(-59).status == "On time")
        #expect(late(59).spokenStatus == "on time")

        #expect(late(60).minutesLate == 1)
        #expect(late(60).status == "1 min late")
        #expect(late(60).spokenStatus == "1 minute late")
        #expect(late(119).status == "1 min late")
        #expect(late(120).status == "2 min late")
        #expect(late(120).spokenStatus == "2 minutes late")
        #expect(late(75 * 60).status == "75 min late")

        #expect(late(-60).minutesLate == -1)
        #expect(late(-60).status == "1 min early")
        #expect(late(-60).spokenStatus == "1 minute early")
        #expect(late(-119).status == "1 min early")
        #expect(late(-180).status == "3 min early")
        #expect(late(-180).spokenStatus == "3 minutes early")
    }

    @Test func aRideGetsItsLiveDepartureAndArrival() async throws {
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live)

        await askOnce(model)

        let times = try #require(model.times(for: next))
        #expect(times.departure == LiveTime(time: adelaide(2027, 1, 5, 10, 17), scheduled: adelaide(2027, 1, 5, 10, 15)))
        #expect(times.arrival == LiveTime(time: adelaide(2027, 1, 5, 10, 37), scheduled: adelaide(2027, 1, 5, 10, 35)))
        #expect(times.departure?.minutesLate == 2)
        #expect(times.arrival?.minutesLate == 2)
        #expect(!model.needsNewTimetable)
    }

    @Test func aRideWithOnlyALiveArrival() async throws {
        // Under way: the feed has dropped the stop it left from.
        let ride = LiveFixtures.ride(1, leaves: adelaide(2027, 1, 5, 9, 50))
        let live = FakeLive(predictionsByTrip: [1: LiveFixtures.arrivalOnly(for: ride, late: 180)])
        let model = model([ride], live: live)

        await askOnce(model)

        let times = try #require(model.times(for: ride))
        #expect(times.departure == nil)
        #expect(times.arrival == LiveTime(time: adelaide(2027, 1, 5, 10, 13), scheduled: adelaide(2027, 1, 5, 10, 10)))
    }

    @Test func aRideTheFeedDoesNotMentionHasNoLiveTimes() async {
        let other = LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 10, 30))
        // The feed has trip 2 only, and for trip 1 stops it does not call at.
        let elsewhere = [LiveStopTime(sequence: 1, stopID: 999, arrival: adelaide(2027, 1, 5, 10, 16))]
        let live = FakeLive(predictionsByTrip: [1: elsewhere, 2: LiveFixtures.stopTimes(for: other, late: 0)])
        let model = model([next, other], live: live)

        await askOnce(model)

        #expect(await live.log.predictionRequests == [[1, 2]])
        #expect(model.times(for: next) == nil)
        #expect(model.times(for: other)?.departure?.minutesLate == 0)
        #expect(model.times == [other: LiveFixtures.times(for: other, late: 0)])
    }

    // MARK: Failures

    @Test func aFailureKeepsTheLastAnswerUntilItIsStale() async {
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.times(for: next) != nil)

        // The backend goes away: the last answer stays, and nothing is said
        // about it.
        await live.set(failure: .unavailable("offline"))
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(model.times(for: next) == LiveFixtures.times(for: next, late: 120))
        #expect(!model.needsNewTimetable)

        // Still away once that answer is too old to call live: no live times.
        clock.advance(by: LiveTimesModel.staleAge + 1)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(model.times.isEmpty)
        #expect(!model.needsNewTimetable)

        // And comes back.
        await live.set(failure: nil)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 4 })
        #expect(await live.predictionRequests.count == 4)
        #expect(model.times(for: next) == LiveFixtures.times(for: next, late: 120))

        await gate.stop()
        await poll.value
    }

    @Test func aTimetableThatCannotSayItsVersionIsAFailureToo() async {
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live, timetable: PreviewTimetable(failure: .corruptBundle("unreadable")))

        await askOnce(model)

        #expect(await live.log.predictionRequests.isEmpty)
        #expect(model.times.isEmpty)
        #expect(!model.needsNewTimetable)
    }

    @Test func anOutdatedTimetableStopsTheAskingForGood() async {
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.times(for: next) != nil)

        await live.set(failure: .outdatedTimetable(current: 9002))
        await gate.tick()
        // The poll ends by itself: nobody stops it.
        await poll.value

        #expect(model.needsNewTimetable)
        #expect(model.times.isEmpty)
        #expect(await live.predictionRequests.count == 2)
        #expect(await gate.waits.count == 1)

        // Not when the screen comes back, nor when the rides change, nor on a
        // pull to refresh, even with the backend answering again.
        await live.set(failure: nil)
        await model.poll()
        await model.show(rides: [LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 10, 30))])
        await model.ask()
        #expect(await live.predictionRequests.count == 2)
        #expect(model.needsNewTimetable)
    }

    @Test func aNewTimetableStartsTheAskingAgain() async {
        let live = ChangingLive(failure: .outdatedTimetable(current: 9002))
        let model = model([next], live: live)
        await model.poll()
        #expect(model.needsNewTimetable)
        #expect(model.generation == 0)

        // The update is installed. The old rides are dropped with their
        // timetable, and the screen is told to poll again.
        await live.set(failure: nil)
        await live.set(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        model.use(timetable: PreviewTimetable())
        #expect(!model.needsNewTimetable)
        #expect(model.generation == 1)

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(await live.predictionRequests.count == 1)

        // The new timetable's rides arrive.
        await model.show(rides: [next])
        #expect(await live.predictionRequests == [[1], [1]])
        #expect(model.times(for: next) != nil)

        await gate.stop()
        await poll.value
    }

    @Test func aRetiredModelAsksAndShowsNothing() async {
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([next], late: 120))
        let model = model([next], live: live)
        await askOnce(model)
        #expect(model.times(for: next) != nil)

        model.retire()

        #expect(model.times.isEmpty)
        #expect(!model.needsNewTimetable)
        await model.poll()
        #expect(await live.log.predictionRequests.count == 1)
    }

    @Test func withoutABackendNothingIsAskedOrShown() async {
        let model = model([next], live: nil)

        // Returns at once: there is no wait to stop.
        await model.poll()
        await model.show(rides: [LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 10, 30))])
        await model.ask()

        #expect(model.times.isEmpty)
        #expect(!model.needsNewTimetable)
        #expect(await gate.waits.isEmpty)
    }
}
