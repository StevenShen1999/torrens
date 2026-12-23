import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// The journey screen with live times.
@MainActor
@Suite struct LiveJourneyScreenTests {
    // 10:02 on Tuesday 5 January 2027.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let gate = PollGate()
    private let start = adelaide(2027, 1, 5, 10, 15)

    private func clock(_ hour: Int, _ minute: Int) -> String {
        TimeText.clock(adelaide(2027, 1, 5, hour, minute), locale: australia)
    }

    private func model(_ journey: Journey, live: (any LiveQuerying)?) -> JourneyDetailModel {
        let liveTimes = LiveTimesModel(rides: journey.rides, timetable: PreviewTimetable(), live: live, now: clock.read, pause: gate.pause)
        return JourneyDetailModel(journey: journey, liveTimes: liveTimes)
    }

    /// Asks for live times once, as the screen does when it appears, then
    /// leaves the poll waiting for its next tick.
    private func appear(_ model: JourneyDetailModel) async -> Task<Void, Never> {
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

    private func part(_ id: String, of model: JourneyDetailModel) throws -> JourneyPart {
        try #require(model.parts.first { $0.id == id })
    }

    // MARK: Rides

    @Test func eachRideShowsItsLiveTimes() async throws {
        // Bus 10:15 to 10:35, a walk, train 10:45 to 11:05, all two minutes late.
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions(journey.rides, late: 120))
        let model = model(journey, live: live)
        let poll = await appear(model)

        #expect(await live.log.predictionRequests == [journey.rides.map(\.tripID)])
        let bus = try #require(model.liveTimes(for: journey.rides[0]))
        #expect(bus.departure?.time == adelaide(2027, 1, 5, 10, 17))
        #expect(bus.arrival?.time == adelaide(2027, 1, 5, 10, 37))
        #expect(bus.line == "Live · 2 min late")
        #expect(bus.isLate)
        let train = try #require(model.liveTimes(for: journey.rides[1]))
        #expect(train.departure?.time == adelaide(2027, 1, 5, 10, 47))
        #expect(train.arrival?.time == adelaide(2027, 1, 5, 11, 7))

        #expect(
            try part("leg-0", of: model).spoken(live: bus, locale: australia)
                == "Bus B1 to Zone A Hilltop Interchange, board at Stop 1 King St - North side, \(clock(10, 17)), live, 2 minutes late, 10 King St, City, get off at Zone A Hilltop Interchange, \(clock(10, 37)), live, 2 minutes late, Hilltop Shopping Centre, Hilltop, 20 minutes"
        )

        await finish(poll)
    }

    @Test func aRideWithNoLiveTimesReadsAsItAlwaysDid() async throws {
        // Only the bus is in the feed.
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([journey.rides[0]], late: 120))
        let model = model(journey, live: live)
        let poll = await appear(model)

        #expect(model.liveTimes(for: journey.rides[0]) != nil)
        #expect(model.liveTimes(for: journey.rides[1]) == nil)
        let train = try part("leg-2", of: model)
        #expect(train.spoken(live: nil, locale: australia) == train.spoken(locale: australia))
        #expect(!train.spoken(locale: australia).contains("live"))

        await finish(poll)
    }

    @Test func aRideUnderWaySaysOnlyItsLiveArrival() async throws {
        // 10:20: the train left at 10:15 and the feed has only its arrival.
        clock.now = adelaide(2027, 1, 5, 10, 20)
        let journey = JourneyFixtures.direct(at: start)
        let live = FakeLive(predictionsByTrip: [journey.rides[0].tripID: LiveFixtures.arrivalOnly(for: journey.rides[0], late: 180)])
        let model = model(journey, live: live)
        let poll = await appear(model)

        let times = try #require(model.liveTimes(for: journey.rides[0]))
        #expect(times.departure == nil)
        #expect(times.line == "Live · arrives 3 min late")
        #expect(
            try part("leg-0", of: model).spoken(live: times, locale: australia)
                == "Train HILL to Hilltop Station, board at City Station, \(clock(10, 15)), 1 North Tce, City, get off at Hilltop Station, \(clock(10, 38)), live, 3 minutes late, 20 minutes"
        )
        // The header: it has left, and gets in at the live time.
        #expect(!model.showsCountdown(at: clock.now))
        #expect(
            model.spokenHeader(now: clock.now, locale: australia)
                == "City Station to Hilltop Station, left \(clock(10, 15)), arrives \(clock(10, 38)), live, 3 minutes late, takes 23 minutes, Direct, Train HILL"
        )

        await finish(poll)
    }

    // MARK: Header

    @Test func theHeaderUsesLiveTimesAndCountsDownToThem() async throws {
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions(journey.rides, late: 120))
        let model = model(journey, live: live)

        // Before the first answer: the timetable.
        #expect(model.live == JourneyLive())
        #expect(model.spokenHeader(now: clock.now, locale: australia).contains("leaves in 13 minutes, \(clock(10, 15)), arrives \(clock(11, 5)),"))

        let poll = await appear(model)

        #expect(model.live.departure(of: journey) == adelaide(2027, 1, 5, 10, 17))
        #expect(model.live.arrival(of: journey) == adelaide(2027, 1, 5, 11, 7))
        #expect(model.live.line == "Live · 2 min late")
        #expect(
            model.spokenHeader(now: clock.now, locale: australia)
                == "Stop 1 King St - North side to City Station, leaves in 15 minutes, \(clock(10, 17)), live, 2 minutes late, arrives \(clock(11, 7)), live, 2 minutes late, takes 50 minutes, 1 change, Bus B1, then walk 150 metres, then Train HILL"
        )

        await finish(poll)
    }

    @Test func theCountdownLastsUntilTheLiveDeparture() async throws {
        let journey = JourneyFixtures.direct(at: start)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions(journey.rides, late: 120))
        let model = model(journey, live: live)
        let poll = await appear(model)

        // 10:16: gone by the timetable, a minute to go by the live time.
        #expect(model.showsCountdown(at: adelaide(2027, 1, 5, 10, 16)))
        #expect(model.showsCountdown(at: adelaide(2027, 1, 5, 10, 17)))
        #expect(!model.showsCountdown(at: adelaide(2027, 1, 5, 10, 17, 1)))
        #expect(model.spokenHeader(now: adelaide(2027, 1, 5, 10, 18), locale: australia).contains("left \(clock(10, 17)), live, 2 minutes late"))

        await finish(poll)
    }

    // MARK: Connections

    @Test func aChangeAtRiskIsMarkedOnTheWaitBeforeTheRideYouWouldMiss() async throws {
        // Bus due 10:35, a 150-second walk, a wait, the 10:45 train. The bus
        // is seven minutes late.
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([journey.rides[0]], late: 7 * 60))
        let model = model(journey, live: live)
        #expect(model.partsAtRisk.isEmpty)

        let poll = await appear(model)

        #expect(model.parts.map(\.id) == ["leg-0", "leg-1", "wait-1", "leg-2"])
        #expect(model.live.changesAtRisk == [2])
        #expect(model.partsAtRisk == ["wait-1"])
        #expect(try part("wait-1", of: model).spoken(isAtRisk: true, locale: australia) == "Wait at Hilltop Station, 7 minutes wait, connection at risk")
        #expect(model.spokenHeader(now: clock.now, locale: australia).contains("arrives \(clock(11, 5)), connection at risk, takes 43 minutes"))

        await finish(poll)
    }

    @Test func aChangeAtOneStopIsMarkedOnItsWait() async throws {
        // In at 10:25, out at 10:30; the first train is four minutes late.
        let journey = JourneyFixtures.trainChangeTrain(at: start)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([journey.rides[0]], late: 240))
        let model = model(journey, live: live)
        let poll = await appear(model)

        #expect(model.parts.map(\.id) == ["leg-0", "wait-0", "leg-1"])
        #expect(model.partsAtRisk == ["wait-0"])
        #expect(try part("wait-0", of: model).spoken(isAtRisk: true, locale: australia) == "Change at Midway Station, 5 minutes wait, connection at risk")

        await finish(poll)
    }

    @Test func withNoWaitToMarkTheWalkIsMarked() async throws {
        // Bus in at 10:35, a 150-second walk, and the train 20 seconds after
        // that: too short a wait for a row of its own.
        let bus = departure(at: start, route: PreviewTimetable.busRoute, from: PreviewTimetable.kingStreet, to: PreviewTimetable.interchange)
        let walk = Walk(
            from: bus.alightStop, to: JourneyFixtures.stop(PreviewTimetable.hilltop), metres: 150, start: bus.arrival, end: bus.arrival + 150)
        let train = LiveFixtures.ride(2, leaves: adelaide(2027, 1, 5, 10, 37, 50))
        let journey = Journey(legs: [.ride(bus), .walk(walk), .ride(train)])
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([bus], late: 0))
        let model = model(journey, live: live)
        let poll = await appear(model)

        #expect(model.parts.map(\.id) == ["leg-0", "leg-1", "leg-2"])
        // On time, but the timetable's 20 seconds are less than the buffer.
        #expect(model.partsAtRisk == ["leg-1"])
        #expect(try part("leg-1", of: model).spoken(isAtRisk: true, locale: australia).hasSuffix("to Hilltop Station, connection at risk"))

        await finish(poll)
    }

    @Test func aChangeThatHoldsIsNotMarked() async throws {
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions(journey.rides, late: 120))
        let model = model(journey, live: live)
        let poll = await appear(model)

        #expect(model.partsAtRisk.isEmpty)
        #expect(!model.spokenHeader(now: clock.now, locale: australia).contains("at risk"))
        let wait = try part("wait-1", of: model)
        #expect(wait.spoken(isAtRisk: false, locale: australia) == wait.spoken(locale: australia))

        await finish(poll)
    }

    // MARK: No live data

    @Test func withoutABackendTheScreenIsTheTimetable() async {
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let model = model(journey, live: nil)
        // Returns at once: nothing to poll.
        await model.liveTimes?.poll()

        #expect(model.live == JourneyLive())
        #expect(model.liveTimes(for: journey.rides[0]) == nil)
        #expect(model.partsAtRisk.isEmpty)
        #expect(!model.needsNewTimetable)
        #expect(await gate.waits.isEmpty)

        // The model the earlier tests build, with no live model at all.
        let plain = JourneyDetailModel(journey: journey)
        #expect(plain.live == JourneyLive())
        #expect(!plain.needsNewTimetable)
        #expect(plain.spokenHeader(now: clock.now, locale: australia) == model.spokenHeader(now: clock.now, locale: australia))
    }

    @Test func aFailureThenARecovery() async throws {
        let journey = JourneyFixtures.direct(at: start)
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions(journey.rides, late: 120), failure: .unavailable("offline"))
        let model = model(journey, live: live)
        let poll = await appear(model)

        #expect(model.live == JourneyLive())
        #expect(!model.needsNewTimetable)

        await live.set(failure: nil)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(model.live.line == "Live · 2 min late")

        await finish(poll)
    }

    @Test func anOutdatedTimetableShowsTheNoteAndARetiredJourneyDropsIt() async {
        let journey = JourneyFixtures.direct(at: start)
        let live = FakeLive(failure: .outdatedTimetable(current: 9002))
        let model = model(journey, live: live)
        // The poll ends by itself.
        await model.liveTimes?.poll()

        #expect(model.needsNewTimetable)
        #expect(model.live == JourneyLive())
        #expect(await live.log.predictionRequests.count == 1)

        // The update is installed while the screen is open. This journey is
        // from the old timetable: no note, and no live times for it.
        model.liveTimes?.retire()
        await model.liveTimes?.poll()
        #expect(!model.needsNewTimetable)
        #expect(model.live == JourneyLive())
        #expect(await live.log.predictionRequests.count == 1)
    }
}
