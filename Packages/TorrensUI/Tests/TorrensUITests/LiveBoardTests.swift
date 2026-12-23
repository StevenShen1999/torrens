import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// The departures board with live data.
@MainActor
@Suite struct LiveBoardTests {
    private let trainTrip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop)
    private let changeTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.city)
    // 10:02 on Tuesday 5 January 2027. PreviewTimetable runs every 15 minutes.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let gate = PollGate()

    private func model(_ trip: SavedTrip, live: (any LiveQuerying)?, timetable: any TimetableQuerying = PreviewTimetable()) async throws -> BoardModel {
        BoardModel(trip: trip, timetable: timetable, store: try await temporaryStore([trip]), live: live, now: clock.read, pause: gate.pause)
    }

    /// Loads the board and asks for live times once, as the screen does when
    /// it appears, then leaves the poll waiting for its next tick.
    private func appear(_ model: BoardModel) async -> Task<Void, Never> {
        await model.load()
        await model.showLive()
        let poll = Task { await model.liveTimes.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        return poll
    }

    private func finish(_ poll: Task<Void, Never>) async {
        await gate.stop()
        await poll.value
    }

    // MARK: Rows

    @Test func aRowShowsItsLiveTimesAndCountsDownToThem() async throws {
        // Every preview service runs two minutes late.
        let model = try await model(trainTrip, live: PreviewLive(delaySeconds: 120, now: clock.read))
        let poll = await appear(model)

        // The 10:00 comes first: two minutes late, it leaves this minute.
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 0))
        let first = model.journeys[1]
        let live = model.live(for: first)
        #expect(first.departure == adelaide(2027, 1, 5, 10, 15))
        #expect(live.departure(of: first) == adelaide(2027, 1, 5, 10, 17))
        #expect(live.arrival(of: first) == adelaide(2027, 1, 5, 10, 37))
        #expect(live.line == "Live · 2 min late")
        #expect(TimeText.countdown(to: live.departure(of: first), now: clock.now) == "in 15 min")
        #expect(JourneySummary(first).spoken(now: clock.now, live: live, locale: australia).contains("leaves in 15 minutes"))

        await finish(poll)
    }

    @Test func asksOnlyForTheRidesThatCouldBeRunning() async throws {
        let live = FakeLive()
        let model = try await model(trainTrip, live: live)
        let poll = await appear(model)

        // The 9:45 and the 10:00, which may be running late, then ten trains
        // from 10:15 to 12:30; those up to 11:30 leave within 90 minutes.
        #expect(model.rides.count == 12)
        #expect(await live.log.predictionRequests == [Array(model.rides.prefix(8).map(\.tripID))])
        // Without a live time the two that should have left are not listed.
        #expect(model.journeys.count == BoardModel.pageSize)
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))

        await finish(poll)
    }

    @Test func aRowBeyondNinetyMinutesLooksAsItAlwaysDid() async throws {
        let model = try await model(trainTrip, live: PreviewLive(delaySeconds: 120, now: clock.read))
        let poll = await appear(model)

        // The 11:45 train.
        let later = try #require(model.journeys.first { $0.departure == adelaide(2027, 1, 5, 11, 45) })
        #expect(model.live(for: later) == JourneyLive())
        #expect(
            JourneySummary(later).spoken(now: clock.now, live: model.live(for: later), locale: australia)
                == JourneySummary(later).spoken(now: clock.now, locale: australia))

        await finish(poll)
    }

    @Test func withoutABackendTheBoardIsTheTimetable() async throws {
        let model = try await model(trainTrip, live: nil)
        await model.load()
        await model.showLive()
        // Returns at once: nothing to poll.
        await model.liveTimes.poll()
        await model.alerts.poll()

        #expect(model.journeys.count == BoardModel.pageSize)
        #expect(model.journeys.allSatisfy { model.live(for: $0) == JourneyLive() })
        #expect(!model.liveTimes.needsNewTimetable)
        #expect(model.alerts.count == 0)
        #expect(await gate.waits.isEmpty)
    }

    @Test func aFailingBackendLeavesTheBoardAsTheTimetable() async throws {
        let live = FakeLive(failure: .unavailable("offline"))
        let model = try await model(trainTrip, live: live)
        let poll = await appear(model)

        #expect(model.phase == .loaded)
        #expect(model.journeys.count == BoardModel.pageSize)
        #expect(model.journeys.allSatisfy { model.live(for: $0) == JourneyLive() })
        #expect(!model.liveTimes.needsNewTimetable)
        #expect(model.errorMessage == nil)

        await finish(poll)
    }

    @Test func liveTimesFollowTheListAsItChanges() async throws {
        let live = FakeLive()
        let model = try await model(trainTrip, live: live)
        let poll = await appear(model)
        #expect(await live.log.predictionRequests.count == 1)

        // The 10:15 goes; the list moves on and live times are asked for
        // again without waiting for the tick.
        clock.now = adelaide(2027, 1, 5, 10, 16)
        await model.refreshIfFirstDeparted()
        await model.showLive()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 30))
        let requests = await live.log.predictionRequests
        #expect(requests.count == 2)
        // The 10:00 and the 10:15, still on their way, then 10:30 to 11:45:
        // six trains within 90 minutes of 10:16.
        #expect(requests.last == Array(model.rides.prefix(8).map(\.tripID)))

        // Nothing changed: nothing asked.
        await model.showLive()
        #expect(await live.log.predictionRequests.count == 2)

        await finish(poll)
    }

    // MARK: Leaving the board

    @Test func aLateJourneyStaysUntilItsLiveDepartureHasPassed() async throws {
        let model = try await model(trainTrip, live: PreviewLive(delaySeconds: 120, now: clock.read))
        let poll = await appear(model)

        // 10:16: past the timetabled 10:15, a minute before the live 10:17.
        clock.now = adelaide(2027, 1, 5, 10, 16)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))
        #expect(TimeText.countdown(to: model.live(for: model.journeys[0]).departure(of: model.journeys[0]), now: clock.now) == "in 1 min")

        // A reload, as on a pull to refresh, keeps it too, at the top, though
        // the timetable no longer lists it.
        await model.load()
        #expect(model.journeys.count == BoardModel.pageSize + 1)
        #expect(model.journeys.map(\.departure).prefix(3) == [adelaide(2027, 1, 5, 10, 15), adelaide(2027, 1, 5, 10, 30), adelaide(2027, 1, 5, 10, 45)])
        #expect(model.canShowMore)

        // 10:17:00 exactly: still "Now".
        clock.now = adelaide(2027, 1, 5, 10, 17)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))

        // A second later it has gone.
        clock.now = adelaide(2027, 1, 5, 10, 17, 1)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 30))
        #expect(model.journeys.count == BoardModel.pageSize)

        await finish(poll)
    }

    @Test func aJourneyOnTimeOrEarlyGoesAtItsTimetabledTime() async throws {
        // Every service runs two minutes early.
        let model = try await model(trainTrip, live: PreviewLive(delaySeconds: -120, now: clock.read))
        let poll = await appear(model)
        #expect(model.live(for: model.journeys[0]).line == "Live · 2 min early")

        // 10:14: its live departure has passed, its timetabled one has not.
        clock.now = adelaide(2027, 1, 5, 10, 14)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))

        clock.now = adelaide(2027, 1, 5, 10, 15, 1)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 30))

        await finish(poll)
    }

    @Test func aLateJourneyKeepsItsPlaceInTimetableOrder() async throws {
        // Only the 10:15 is late, by 20 minutes: it leaves after the 10:30.
        let late = departure(at: adelaide(2027, 1, 5, 10, 15))
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([late], late: 20 * 60))
        let model = try await model(trainTrip, live: live)
        let poll = await appear(model)
        #expect(model.live(for: model.journeys[0]).departure(of: model.journeys[0]) == adelaide(2027, 1, 5, 10, 35))

        // 10:31: the 10:30 has gone, the late 10:15 has not. It stays first.
        clock.now = adelaide(2027, 1, 5, 10, 31)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys.map(\.departure).prefix(3) == [adelaide(2027, 1, 5, 10, 15), adelaide(2027, 1, 5, 10, 45), adelaide(2027, 1, 5, 11, 0)])
        // The page is still ten journeys from the timetable.
        #expect(model.journeys.count == BoardModel.pageSize + 1)

        // Day headers go by timetabled times as well.
        #expect(BoardSection.sections(for: model.journeys, now: clock.now).map(\.header) == [nil])

        await finish(poll)
    }

    @Test func aLateJourneyGoesWhenLiveTimesAreLost() async throws {
        let live = ChangingLive(predictionsByTrip: LiveFixtures.predictions([departure(at: adelaide(2027, 1, 5, 10, 15))], late: 300))
        let model = try await model(trainTrip, live: live)
        let poll = await appear(model)

        clock.now = adelaide(2027, 1, 5, 10, 16)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))

        // The backend fails: without a live time the 10:15 has gone.
        await live.set(failure: .unavailable("offline"))
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        await model.refreshIfFirstDeparted()
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 30))

        await finish(poll)
    }

    // MARK: Connections

    @Test func aRowSaysWhenAConnectionIsAtRisk() async throws {
        // The 10:15 bus is due at 10:35, with a 150-second walk to the 10:45
        // train. Running seven minutes late it gets in at 10:42.
        let bus = departure(
            at: adelaide(2027, 1, 5, 10, 15), route: PreviewTimetable.busRoute, from: PreviewTimetable.kingStreet, to: PreviewTimetable.interchange)
        let live = FakeLive(predictionsByTrip: LiveFixtures.predictions([bus], late: 7 * 60))
        let model = try await model(changeTrip, live: live)
        let poll = await appear(model)

        let first = model.journeys[0]
        #expect(first.rides[0].tripID == bus.tripID)
        #expect(model.live(for: first).isAtRisk)
        #expect(JourneySummary(first).spoken(now: clock.now, live: model.live(for: first), locale: australia).contains("connection at risk"))
        // The next journey's bus is not in the feed: nothing is said of it.
        #expect(!model.live(for: model.journeys[1]).isAtRisk)

        await finish(poll)
    }

    @Test func aConnectionThatHoldsIsNotMarked() async throws {
        // Everything two minutes late: bus in at 10:37, ready at 10:41:30, train at 10:47.
        let model = try await model(changeTrip, live: PreviewLive(delaySeconds: 120, now: clock.read))
        let poll = await appear(model)

        #expect(model.live(for: model.journeys[0]).line == "Live · 2 min late")
        #expect(model.journeys.allSatisfy { !model.live(for: $0).isAtRisk })

        await finish(poll)
    }

    // MARK: Alerts and the note

    @Test func theBoardCountsAlertsForTheRoutesOnScreen() async throws {
        let live = FakeLive(alertList: [LiveFixtures.alert("a"), LiveFixtures.alert("b", routes: ["B1"])])
        let model = try await model(changeTrip, live: live)
        await model.load()
        await model.showLive()

        let poll = Task { await model.alerts.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        let scope = AlertScope(routeIDs: ["B1", "HILL"])
        #expect(await live.log.alertRequests == [scope])
        #expect(model.alerts.count == 2)
        #expect(model.alerts.scope == scope)

        await finish(poll)
    }

    @Test func reversingTheTripKeepsTheCountWhenTheRoutesAreTheSame() async throws {
        // King St to the Hilltop Interchange is bus B1, and so is the way back.
        let trip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange)
        let live = FakeLive(alertList: [LiveFixtures.alert("a", routes: ["B1"])])
        let model = try await model(trip, live: live)
        await model.load()
        await model.showLive()
        let poll = Task { await model.alerts.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.alerts.count == 1)

        await model.reverse()
        await model.showLive()

        // The rides differ, the routes do not: no second request.
        #expect(model.rides.first?.boardStop.id == PreviewTimetable.interchange.id)
        #expect(await live.log.alertRequests == [AlertScope(routeIDs: ["B1"])])
        #expect(model.alerts.count == 1)

        await finish(poll)
    }

    @Test func anOutdatedTimetableShowsTheNoteUntilTheTimetableIsUpdated() async throws {
        let live = ChangingLive(failure: .outdatedTimetable(current: 9002))
        let model = try await model(trainTrip, live: live)
        await model.load()
        await model.showLive()
        // The poll ends by itself.
        await model.liveTimes.poll()

        #expect(model.liveTimes.needsNewTimetable)
        #expect(model.phase == .loaded)
        #expect(model.journeys.count == BoardModel.pageSize)
        #expect(await live.predictionRequests.count == 1)
        let generation = model.liveTimes.generation

        // The update is installed: the note goes, the screen polls again,
        // and the new timetable's rides get their live times.
        await live.set(failure: nil)
        await live.set(predictionsByTrip: LiveFixtures.predictions(model.rides, late: 60))
        await model.use(timetable: PreviewTimetable())
        #expect(!model.liveTimes.needsNewTimetable)
        #expect(model.liveTimes.generation == generation + 1)

        let poll = Task { await model.liveTimes.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(await live.predictionRequests.count == 2)
        #expect(model.live(for: model.journeys[0]).line == "Live · 1 min late")

        await finish(poll)
    }
}
