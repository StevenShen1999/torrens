import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// The service screen with live times: every stop of one service, with when
/// it is now expected at the stops ahead.
@MainActor
@Suite struct LiveServiceTests {
    // 10:15 on Tuesday 5 January 2027.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 15))
    private let gate = PollGate()
    private let tripID = 77

    /// Five stops ten minutes apart: 10:00, 10:10, 10:20, 10:30, 10:40.
    private let calls: [StopCall] = (0..<5).map { index in
        let time = adelaide(2027, 1, 5, 10, 0).addingTimeInterval(Double(index) * 600)
        return StopCall(sequence: index, stop: StopRef(id: index + 1, name: "Stop \(index + 1)"), arrival: time, departure: time)
    }

    /// The user rides from stop 2 (10:10) to stop 4 (10:30).
    private var ride: Departure {
        var ride = departure(at: calls[1].departure)
        ride.tripID = tripID
        ride.boardStop = calls[1].stop
        ride.alightStop = calls[3].stop
        ride.arrival = calls[3].arrival
        return ride
    }

    private func clock(_ hour: Int, _ minute: Int) -> String {
        TimeText.clock(adelaide(2027, 1, 5, hour, minute), locale: australia)
    }

    /// The feed's entries for the stops at these positions, each so many
    /// seconds late.
    private func feed(_ positions: [Int], late seconds: TimeInterval, calls: [StopCall]? = nil) -> [Int: [LiveStopTime]] {
        let calls = calls ?? self.calls
        return [
            tripID: positions.map { LiveStopTime(sequence: 30 + $0, stopID: calls[$0].stop.id, arrival: calls[$0].arrival.addingTimeInterval(seconds)) }
        ]
    }

    private func model(live: (any LiveQuerying)?, calls: [StopCall]? = nil, ride: Departure? = nil) -> ServiceDetailModel {
        let timetable = FakeTimetable(callList: calls ?? self.calls)
        let liveTimes = LiveTimesModel(timetable: timetable, live: live, now: clock.read, pause: gate.pause)
        return ServiceDetailModel(departure: ride ?? self.ride, timetable: timetable, liveTimes: liveTimes)
    }

    /// Loads the stops and asks for live times once, as the screen does when
    /// it appears, then leaves the poll waiting for its next tick.
    private func appear(_ model: ServiceDetailModel) async -> Task<Void, Never> {
        await model.load()
        let poll = Task {
            if let liveTimes = model.liveTimes { await liveTimes.poll() }
        }
        #expect(await settled { await gate.waits.count == 1 })
        return poll
    }

    private func finish(_ poll: Task<Void, Never>) async {
        await gate.stop()
        await poll.value
    }

    // MARK: Where the screen opens

    /// A long service: twelve stops five minutes apart from 10:00. The user
    /// rides from the seventh (10:30) to the tenth (10:45).
    private var longCalls: [StopCall] {
        (0..<12).map { index in
            let time = adelaide(2027, 1, 5, 10, 0).addingTimeInterval(Double(index) * 300)
            return StopCall(sequence: index, stop: StopRef(id: index + 1, name: "Stop \(index + 1)"), arrival: time, departure: time)
        }
    }

    private var longRide: Departure {
        var ride = departure(at: longCalls[6].departure)
        ride.tripID = tripID
        ride.boardStop = longCalls[6].stop
        ride.alightStop = longCalls[9].stop
        ride.arrival = longCalls[9].arrival
        return ride
    }

    @Test func theScreenOpensWhereTheUserBoards() async {
        let model = model(live: nil, calls: longCalls, ride: longRide)
        #expect(model.focusRow == nil)
        #expect(model.scrollTarget == nil)

        await model.load()

        // The seventh stop, which goes to the top of the screen.
        #expect(model.focusRow == 6)
        #expect(model.scrollTarget == 6)
    }

    @Test func aRideFromTheSecondStopOpensThereToo() async {
        let model = model(live: nil)
        await model.load()
        #expect(model.focusRow == 1)
        #expect(model.scrollTarget == 1)
    }

    @Test func onceTheVehicleHasLeftTheScreenFollowsItToTheNextStop() async {
        // 10:37: it has left the user's stop and is next at the ninth, on time.
        clock.now = adelaide(2027, 1, 5, 10, 37)
        let live = FakeLive(predictionsByTrip: feed([8, 9, 10, 11], late: 0, calls: longCalls))
        let model = model(live: live, calls: longCalls, ride: longRide)
        let poll = await appear(model)

        #expect(model.rows[6].isPassed)
        #expect(model.focusRow == 8)
        #expect(model.scrollTarget == 8)

        await finish(poll)
    }

    @Test func aVehicleStillOnItsWayLeavesTheScreenAtTheBoardingStop() async {
        // 10:12: it is next at the fourth stop, well before the user's.
        clock.now = adelaide(2027, 1, 5, 10, 12)
        let live = FakeLive(predictionsByTrip: feed(Array(3..<12), late: 120, calls: longCalls))
        let model = model(live: live, calls: longCalls, ride: longRide)
        let poll = await appear(model)

        #expect(!model.rows[6].isPassed)
        #expect(model.focusRow == 6)
        #expect(model.scrollTarget == 6)
        // The stops from the vehicle on have live times, two minutes late,
        // so their rows are taller than they were on the timetable alone.
        // Three of them are above the user's stop and push it down.
        #expect(model.rowShapes == [0, 0, 0, 2, 2, 2, 2, 2, 2, 2, 2, 2])

        await finish(poll)
    }

    @Test func withoutLiveTimesEveryRowIsATimetableRow() async {
        let model = model(live: nil, calls: longCalls, ride: longRide)
        await model.load()
        #expect(model.rowShapes == Array(repeating: 0, count: 12))
    }

    @Test func aRideFromTheFirstStopNeedsNoScrolling() async {
        var ride = longRide
        ride.boardStop = longCalls[0].stop
        ride.departure = longCalls[0].departure
        let model = model(live: nil, calls: longCalls, ride: ride)
        await model.load()

        #expect(model.focusRow == 0)
        #expect(model.scrollTarget == nil)
    }

    @Test func pastTheUsersStopTheScreenStaysOnWhereTheyGetOff() async {
        // 10:52: the vehicle is beyond the stop the user got off at.
        clock.now = adelaide(2027, 1, 5, 10, 52)
        let live = FakeLive(predictionsByTrip: feed([11], late: 0, calls: longCalls))
        let model = model(live: live, calls: longCalls, ride: longRide)
        let poll = await appear(model)

        #expect(model.focusRow == 9)
        #expect(model.scrollTarget == 9)

        await finish(poll)
    }

    @Test func liveColoursFollowHowLateATimeIs() {
        let due = adelaide(2027, 1, 5, 10, 10)
        #expect(LiveStyle.color(for: LiveTime(time: due.addingTimeInterval(120), scheduled: due)) == LiveStyle.late)
        #expect(LiveStyle.color(for: LiveTime(time: due.addingTimeInterval(59), scheduled: due)) == LiveStyle.onTime)
        #expect(LiveStyle.color(for: LiveTime(time: due.addingTimeInterval(-180), scheduled: due)) == LiveStyle.onTime)
    }

    // MARK: Rows

    @Test func aServiceInProgressShowsExpectedArrivalsAheadAndPassedStopsBehind() async {
        // 10:15: the vehicle has left stops 1 and 2 and runs three minutes late.
        let live = FakeLive(predictionsByTrip: feed([2, 3, 4], late: 180))
        let model = model(live: live)
        let poll = await appear(model)

        let rows = model.rows
        #expect(rows.map(\.role) == [.before, .board, .onboard, .alight, .after])
        #expect(rows.map(\.isPassed) == [true, true, false, false, false])
        // Passed stops keep their timetable time.
        #expect(rows[0].live == nil)
        #expect(rows[1].live == nil)
        #expect(rows[1].shownTime == adelaide(2027, 1, 5, 10, 10))
        // The stops ahead show when the vehicle is expected, with the
        // timetable time beside it.
        #expect(rows[2].live == LiveTime(time: adelaide(2027, 1, 5, 10, 23), scheduled: adelaide(2027, 1, 5, 10, 20)))
        #expect(rows[2].shownTime == adelaide(2027, 1, 5, 10, 23))
        #expect(rows[2].replacedTime == adelaide(2027, 1, 5, 10, 20))
        #expect(rows[2].live?.status == "3 min late")
        #expect(rows[3].shownTime == adelaide(2027, 1, 5, 10, 33))
        #expect(rows[4].shownTime == adelaide(2027, 1, 5, 10, 43))
        // The timetable's own times are untouched underneath.
        #expect(rows.map(\.time) == calls.map(\.arrival))

        await finish(poll)
    }

    @Test func aServiceNotYetStartedHasNoPassedStops() async {
        // 9:00: an hour before the first stop. The feed lists the whole trip.
        clock.now = adelaide(2027, 1, 5, 9, 0)
        let live = FakeLive(predictionsByTrip: feed([0, 1, 2, 3, 4], late: 120))
        let model = model(live: live)
        let poll = await appear(model)

        #expect(await live.log.predictionRequests == [[tripID]])
        let rows = model.rows
        #expect(rows.allSatisfy { !$0.isPassed })
        #expect(rows.map(\.shownTime) == calls.map { $0.arrival.addingTimeInterval(120) })
        #expect(rows.allSatisfy { $0.live?.status == "2 min late" })
        #expect(model.liveLine == "Live · 2 min late")

        await finish(poll)
    }

    @Test func aServiceThatHasFinishedIsTheTimetable() async {
        // 10:41: a minute after the last stop. Nothing is asked.
        clock.now = adelaide(2027, 1, 5, 10, 41)
        let live = FakeLive(predictionsByTrip: feed([4], late: 0))
        let model = model(live: live)
        let poll = await appear(model)

        #expect(await live.log.predictionRequests.isEmpty)
        #expect(model.rows.allSatisfy { $0.live == nil && !$0.isPassed })
        #expect(model.rows.map(\.shownTime) == calls.map(\.arrival))
        #expect(model.liveLine == nil)

        await finish(poll)
    }

    @Test func aStopTheFeedSkipsShowsItsTimetableTime() async {
        // The feed has stops 3 and 5, not 4.
        let live = FakeLive(predictionsByTrip: feed([2, 4], late: 180))
        let model = model(live: live)
        let poll = await appear(model)

        let rows = model.rows
        #expect(rows[3].live == nil)
        #expect(rows[3].shownTime == adelaide(2027, 1, 5, 10, 30))
        #expect(rows[3].replacedTime == nil)
        // It is ahead of the vehicle all the same.
        #expect(rows.map(\.isPassed) == [true, true, false, false, false])
        #expect(rows[4].live?.minutesLate == 3)

        await finish(poll)
    }

    @Test func theTimesDifferStopByStop() async {
        // Four minutes late at stop 3, two at stop 4, on time at stop 5.
        let entries = [
            LiveStopTime(sequence: 31, stopID: 3, arrival: adelaide(2027, 1, 5, 10, 24)),
            LiveStopTime(sequence: 32, stopID: 4, arrival: adelaide(2027, 1, 5, 10, 32)),
            LiveStopTime(sequence: 33, stopID: 5, arrival: adelaide(2027, 1, 5, 10, 40, 30)),
        ]
        let model = model(live: FakeLive(predictionsByTrip: [tripID: entries]))
        let poll = await appear(model)

        #expect(model.rows.map { $0.live?.status } == [nil, nil, "4 min late", "2 min late", "On time"])
        // The header goes by the next stop.
        #expect(model.liveLine == "Live · 4 min late")
        #expect(model.isLate)

        await finish(poll)
    }

    @Test func aLoopGivesEachCallItsOwnExpectedArrival() async {
        // Stops 1, 2, 1, 2, 3: the vehicle has been round once.
        let loop: [StopCall] = [1, 2, 1, 2, 3].enumerated().map { index, stop in
            let time = adelaide(2027, 1, 5, 10, 0).addingTimeInterval(Double(index) * 600)
            return StopCall(sequence: index, stop: StopRef(id: stop, name: "Stop \(stop)"), arrival: time, departure: time)
        }
        var ride = self.ride
        ride.boardStop = loop[2].stop
        ride.departure = loop[2].departure
        ride.alightStop = loop[4].stop
        ride.arrival = loop[4].arrival
        let live = FakeLive(predictionsByTrip: feed([2, 3, 4], late: 60, calls: loop))
        let model = model(live: live, calls: loop, ride: ride)
        let poll = await appear(model)

        let rows = model.rows
        #expect(rows.map(\.role) == [.before, .before, .board, .onboard, .alight])
        #expect(rows.map(\.isPassed) == [true, true, false, false, false])
        #expect(rows.map { $0.live?.time } == [nil, nil, adelaide(2027, 1, 5, 10, 21), adelaide(2027, 1, 5, 10, 31), adelaide(2027, 1, 5, 10, 41)])

        await finish(poll)
    }

    @Test func whereYouBoardTheExpectedArrivalStandsForTheDeparture() async {
        // Every stop is reached two minutes before the vehicle leaves it.
        clock.now = adelaide(2027, 1, 5, 9, 30)
        let dwelling = calls.map { StopCall(sequence: $0.sequence, stop: $0.stop, arrival: $0.arrival, departure: $0.arrival.addingTimeInterval(120)) }
        var ride = self.ride
        ride.departure = dwelling[1].departure
        // The feed has the vehicle arriving everywhere three minutes late.
        let live = FakeLive(predictionsByTrip: feed([0, 1, 2, 3, 4], late: 180, calls: dwelling))
        let model = model(live: live, calls: dwelling, ride: ride)
        let poll = await appear(model)

        let rows = model.rows
        #expect(rows.map(\.role) == [.before, .board, .onboard, .alight, .after])
        // Boarding: it leaves as late as it arrives, so against the 10:12
        // departure it is three minutes late too.
        #expect(rows[1].live == LiveTime(time: adelaide(2027, 1, 5, 10, 15), scheduled: adelaide(2027, 1, 5, 10, 12)))
        #expect(rows[1].live?.status == "3 min late")
        // Everywhere else: against the timetabled arrival.
        #expect(rows[2].live == LiveTime(time: adelaide(2027, 1, 5, 10, 23), scheduled: adelaide(2027, 1, 5, 10, 20)))
        #expect(rows[2].replacedTime == adelaide(2027, 1, 5, 10, 20))
        #expect(rows[3].live?.status == "3 min late")

        await finish(poll)
    }

    // MARK: On time, late, early

    @Test(arguments: [
        (0.0, "On time", false), (59.0, "On time", false), (-59.0, "On time", false),
        (60.0, "1 min late", true), (119.0, "1 min late", true), (120.0, "2 min late", true),
        (-60.0, "1 min early", true), (-180.0, "3 min early", true),
    ])
    func withinFiftyNineSecondsIsOnTimeAndHidesTheTimetableTime(late seconds: Double, status: String, keepsTimetable: Bool) async {
        let model = model(live: FakeLive(predictionsByTrip: feed([2, 3, 4], late: seconds)))
        let poll = await appear(model)

        let row = model.rows[2]
        #expect(row.live?.status == status)
        // The expected arrival is shown either way.
        #expect(row.shownTime == adelaide(2027, 1, 5, 10, 20).addingTimeInterval(seconds))
        #expect(row.replacedTime == (keepsTimetable ? adelaide(2027, 1, 5, 10, 20) : nil))
        #expect(model.liveLine == "Live · \(status)")
        #expect(model.isLate == (seconds >= 60))

        await finish(poll)
    }

    // MARK: What VoiceOver says

    @Test func aRowSaysItsLiveTimeAndWhichStopsArePassed() async {
        let live = FakeLive(predictionsByTrip: feed([2, 3, 4], late: 180))
        let model = model(live: live)
        let poll = await appear(model)

        #expect(
            model.rows.map { $0.spoken(locale: australia) } == [
                "Stop 1, \(clock(10, 0)), before you board, passed",
                "Stop 2, \(clock(10, 10)), Board here, passed",
                "Stop 3, \(clock(10, 23)), live, 3 minutes late, timetable \(clock(10, 20))",
                "Stop 4, \(clock(10, 33)), live, 3 minutes late, timetable \(clock(10, 30)), Get off here",
                "Stop 5, \(clock(10, 43)), live, 3 minutes late, timetable \(clock(10, 40)), after you get off",
            ])

        await finish(poll)
    }

    @Test func aRowOnTimeSaysSoWithoutTheTimetableTime() async {
        let model = model(live: FakeLive(predictionsByTrip: feed([2, 3, 4], late: 20)))
        let poll = await appear(model)

        #expect(model.rows[2].spoken(locale: australia) == "Stop 3, \(clock(10, 20)), live, on time")

        await finish(poll)
    }

    @Test func withoutLiveTimesARowSaysWhatItAlwaysSaid() async {
        let model = ServiceDetailModel(departure: ride, timetable: FakeTimetable(callList: calls))
        await model.load()

        #expect(
            model.rows.map { $0.spoken(locale: australia) } == [
                "Stop 1, \(clock(10, 0)), before you board",
                "Stop 2, \(clock(10, 10)), Board here",
                "Stop 3, \(clock(10, 20))",
                "Stop 4, \(clock(10, 30)), Get off here",
                "Stop 5, \(clock(10, 40)), after you get off",
            ])
        #expect(model.liveLine == nil)
        #expect(!model.needsNewTimetable)
    }

    // MARK: When it asks

    @Test func asksOnlyWhenThisRunCouldBeTheOneHappeningNow() async {
        // 8:29:59: a second more than 90 minutes before the first stop.
        clock.now = adelaide(2027, 1, 5, 8, 29, 59)
        let live = FakeLive(predictionsByTrip: feed([0, 1, 2, 3, 4], late: 0))
        let model = model(live: live)
        let poll = await appear(model)
        #expect(await live.log.predictionRequests.isEmpty)
        #expect(model.rows.allSatisfy { $0.live == nil })

        // 8:30: 90 minutes before. Now it could be.
        clock.now = adelaide(2027, 1, 5, 8, 30)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.predictionRequests == [[tripID]])
        #expect(model.rows.allSatisfy { $0.live != nil })

        // 10:40: arriving at the last stop.
        clock.now = adelaide(2027, 1, 5, 10, 40)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(await live.log.predictionRequests.count == 2)

        // 10:40:01: finished. Nothing more is asked, and nothing is shown.
        clock.now = adelaide(2027, 1, 5, 10, 40, 1)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 4 })
        #expect(await live.log.predictionRequests.count == 2)
        #expect(model.rows.allSatisfy { $0.live == nil && !$0.isPassed })

        await finish(poll)
    }

    @Test func itIsTheWholeServiceThatIsAskedAboutNotTheUsersRide() {
        let whole = ServiceDetailModel.wholeTrip(of: ride, calls: calls)

        #expect(whole?.tripID == tripID)
        #expect(whole?.departure == adelaide(2027, 1, 5, 10, 0))
        #expect(whole?.arrival == adelaide(2027, 1, 5, 10, 40))
        #expect(whole?.boardStop == calls[0].stop)
        #expect(whole?.alightStop == calls[4].stop)
        #expect(ServiceDetailModel.wholeTrip(of: ride, calls: []) == nil)
        #expect(ServiceDetailModel.wholeTrip(of: ride, calls: [calls[0]]) == nil)
    }

    @Test func asksEveryThirtySecondsAndFollowsTheVehicle() async {
        let live = ChangingLive(predictionsByTrip: feed([2, 3, 4], late: 180))
        let model = model(live: live)
        let poll = await appear(model)

        #expect(await live.predictionRequests == [[tripID]])
        #expect(await live.feedVersions == [9001])
        #expect(await gate.waits == [.seconds(30)])
        #expect(model.rows.map(\.isPassed) == [true, true, false, false, false])

        // The vehicle reaches stop 3 and makes up a minute.
        await live.set(predictionsByTrip: feed([3, 4], late: 120))
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.predictionRequests.count == 2)
        #expect(model.rows.map(\.isPassed) == [true, true, true, false, false])
        #expect(model.rows[3].live?.status == "2 min late")
        #expect(model.liveLine == "Live · 2 min late")
        #expect(await gate.waits == [.seconds(30), .seconds(30)])

        // The screen goes away: SwiftUI cancels the task.
        poll.cancel()
        await gate.tick()
        await poll.value
        #expect(await live.predictionRequests.count == 2)
    }

    // MARK: No live data

    @Test func aServiceTheFeedDoesNotMentionIsTheTimetable() async {
        let live = FakeLive(predictionsByTrip: [999: []])
        let model = model(live: live)
        let poll = await appear(model)

        #expect(await live.log.predictionRequests == [[tripID]])
        #expect(model.rows.allSatisfy { $0.live == nil && !$0.isPassed })
        #expect(model.liveLine == nil)
        #expect(!model.isLate)

        await finish(poll)
    }

    @Test func anotherDaysRunOfTheTripIsIgnored() async {
        // The feed's times are a day later: nothing is live, nothing passed.
        let live = FakeLive(predictionsByTrip: feed([2, 3, 4], late: 24 * 3600))
        let model = model(live: live)
        let poll = await appear(model)

        #expect(model.rows.allSatisfy { $0.live == nil && !$0.isPassed })
        #expect(model.liveLine == nil)

        await finish(poll)
    }

    @Test func aFailureHidesLiveTimesAndTheNextTickTriesAgain() async {
        let live = ChangingLive(predictionsByTrip: feed([2, 3, 4], late: 180), failure: .unavailable("offline"))
        let model = model(live: live)
        let poll = await appear(model)

        #expect(model.phase == .loaded)
        #expect(model.rows.allSatisfy { $0.live == nil && !$0.isPassed })
        #expect(model.liveLine == nil)
        #expect(!model.needsNewTimetable)

        await live.set(failure: nil)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(model.liveLine == "Live · 3 min late")

        // A later failure keeps the last answer...
        await live.set(failure: .unavailable("offline"))
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(model.liveLine == "Live · 3 min late")

        // ...until it is too old to call live.
        clock.advance(by: LiveTimesModel.staleAge + 1)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 4 })
        #expect(model.liveLine == nil)
        #expect(model.rows.map(\.shownTime) == calls.map(\.arrival))

        await finish(poll)
    }

    @Test func anOutdatedTimetableShowsTheNoteAndStopsTheAsking() async {
        let live = FakeLive(predictionsByTrip: feed([2, 3, 4], late: 180), failure: .outdatedTimetable(current: 9002))
        let model = model(live: live)
        await model.load()
        // The poll ends by itself.
        await model.liveTimes?.poll()

        #expect(model.needsNewTimetable)
        #expect(model.rows.allSatisfy { $0.live == nil && !$0.isPassed })
        #expect(model.liveLine == nil)
        await model.liveTimes?.poll()
        #expect(await live.log.predictionRequests.count == 1)

        // The update is installed while the screen is open. This service is
        // from the old timetable: no note, and no live times for it.
        model.liveTimes?.retire()
        #expect(!model.needsNewTimetable)
    }

    @Test func withoutABackendNothingIsAskedOrShown() async {
        let model = model(live: nil)
        await model.load()
        // Returns at once: nothing to poll.
        await model.liveTimes?.poll()

        #expect(model.phase == .loaded)
        #expect(model.rows.count == 5)
        #expect(model.rows.allSatisfy { $0.live == nil && !$0.isPassed })
        #expect(model.liveLine == nil)
        #expect(!model.needsNewTimetable)
        #expect(await gate.waits.isEmpty)
    }

    @Test func aServiceThatCannotBeLoadedAsksForNothing() async {
        let live = FakeLive(predictionsByTrip: feed([2, 3, 4], late: 180))
        let timetable = FakeTimetable(callList: [])
        let liveTimes = LiveTimesModel(timetable: timetable, live: live, now: clock.read, pause: gate.pause)
        let model = ServiceDetailModel(departure: ride, timetable: timetable, liveTimes: liveTimes)
        let poll = await appear(model)

        #expect(model.rows.isEmpty)
        #expect(await live.log.predictionRequests.isEmpty)
        #expect(model.liveLine == nil)

        await finish(poll)
    }
}
