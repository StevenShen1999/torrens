import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// Journeys that leave the board late or early, by live times.
@MainActor
@Suite struct LiveBoardLateTests {
    private let trainTrip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop)
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let gate = PollGate()

    private func board(live: any LiveQuerying) async throws -> BoardModel {
        BoardModel(
            trip: trainTrip, timetable: PreviewTimetable(), store: try await temporaryStore([trainTrip]), live: live, now: clock.read, pause: gate.pause)
    }

    @Test func aLateJourneyIsBackAfterThreeMinutesAway() async throws {
        let late = departure(at: adelaide(2027, 1, 5, 10, 15))
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([late], late: 10 * 60))
        let model = try await board(live: live)
        await model.load()
        await model.showLive()
        let first = Task { await model.liveTimes.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        // 10:16, a fresh answer: the 10:15 is due at 10:25 and stays.
        clock.now = adelaide(2027, 1, 5, 10, 16)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))
        #expect(model.live(for: model.journeys[0]).departure(of: model.journeys[0]) == adelaide(2027, 1, 5, 10, 25))

        // The phone is locked: the poll task is cancelled.
        first.cancel()
        await gate.tick()
        await first.value

        // Unlocked at 10:19. The screen starts the poll again and reloads.
        clock.now = adelaide(2027, 1, 5, 10, 19)
        await live.hold()
        let requests = await live.predictionRequests.count
        let second = Task { await model.liveTimes.poll() }
        #expect(await settled { await live.predictionRequests.count == requests + 1 })
        await model.load()
        await live.release()
        #expect(await settled { await gate.waits.count == 3 })
        await model.showLive()
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))
        await gate.stop()
        await second.value
    }

    @Test func aLateJourneyStaysThroughOneFailedRequest() async throws {
        let late = departure(at: adelaide(2027, 1, 5, 10, 15))
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([late], late: 10 * 60))
        let model = try await board(live: live)
        await model.load()
        await model.showLive()
        let poll = Task { await model.liveTimes.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        clock.now = adelaide(2027, 1, 5, 10, 16)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))

        // One request fails.
        await live.set(failure: .unavailable("busy"))
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        await model.refreshIfFirstDeparted()
        await model.showLive()
        // The next one, 30 s later, works again.
        clock.now = adelaide(2027, 1, 5, 10, 16, 30)
        await live.set(failure: nil)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))
        await gate.stop()
        await poll.value
    }

    @Test func aServiceThatLeftEarlyHasGone() async throws {
        let early = departure(at: adelaide(2027, 1, 5, 10, 15))
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([early], late: -180))
        let model = try await board(live: live)
        await model.load()
        await model.showLive()
        let poll = Task { await model.liveTimes.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.live(for: model.journeys[0]).departure(of: model.journeys[0]) == adelaide(2027, 1, 5, 10, 12))

        // 10:13: it left at 10:12, so the feed lists only the stops still to come.
        clock.now = adelaide(2027, 1, 5, 10, 13)
        await live.set(predictionsByTrip: [early.tripID: LiveFixtures.arrivalOnly(for: early, late: -180)])
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        await model.refreshIfFirstDeparted()
        let first = model.journeys[0]
        let shown = model.live(for: first)
        #expect(first.departure != adelaide(2027, 1, 5, 10, 15))
        await gate.stop()
        await poll.value
    }

    @Test func theServiceScreenAndTheBoardAgreeOnALoop() {
        func time(_ hour: Int, _ minute: Int) -> Date { adelaide(2027, 1, 5, hour, minute) }
        let stops = [(10, time(10, 0)), (30, time(10, 10)), (20, time(10, 25)), (30, time(10, 40))]
        let calls = stops.enumerated().map { index, stop in
            StopCall(sequence: index, stop: StopRef(id: stop.0, name: "S\(stop.0)"), arrival: stop.1, departure: stop.1)
        }
        let feed = stops.enumerated().map { index, stop in LiveStopTime(sequence: index + 1, stopID: stop.0, arrival: stop.1) }
        var ride = departure(at: time(10, 0), rideMinutes: 10)
        ride.tripID = 7
        ride.boardStop = calls[0].stop
        ride.alightStop = calls[1].stop
        ride.boardSequence = 0
        ride.alightSequence = 1
        let whole = LiveTripTimes(stopTimes: feed, calls: calls)
        let ends = LivePredictions(asOf: time(9, 59), trips: [7: feed]).times(for: ride)
        #expect(whole.expected[1] == ends.arrival)
    }

    @Test func aBoardOpenedAfterTheTimetabledTimeShowsALateJourney() async throws {
        // The 10:00 runs ten minutes late; the board opens at 10:02.
        let late = departure(at: adelaide(2027, 1, 5, 10, 0))
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([late], late: 10 * 60))
        let model = try await board(live: live)
        await model.load()
        // Until live times are in, the board is the timetable from now on.
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))
        await model.showLive()
        let poll = Task { await model.liveTimes.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        #expect(model.journeys.count == BoardModel.pageSize + 1)
        let first = model.journeys[0]
        #expect(first.departure == adelaide(2027, 1, 5, 10, 0))
        #expect(model.live(for: first).departure(of: first) == adelaide(2027, 1, 5, 10, 10))
        // "Show later journeys" goes by the timetable's own list.
        #expect(model.canShowMore)

        // It goes once its live departure has passed.
        clock.now = adelaide(2027, 1, 5, 10, 10, 1)
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))
        await gate.stop()
        await poll.value
    }

    @Test func withoutABackendNothingBeforeNowIsLookedUp() async throws {
        let timetable = FakeTimetable()
        let model = BoardModel(
            trip: trainTrip, timetable: timetable, store: try await temporaryStore([trainTrip]), live: nil, now: clock.read, pause: gate.pause)
        await model.load()
        #expect(await timetable.log.journeyRequests.map(\.after) == [clock.now])
        #expect(model.rides.count == BoardModel.pageSize)
    }
}
