import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

@MainActor
@Suite struct BoardModelTests {
    private let trainTrip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop)
    // 10:02 on Tuesday 5 January 2027. PreviewTimetable runs every 15 minutes.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))

    private func model(_ trip: SavedTrip, _ timetable: any TimetableQuerying = PreviewTimetable(), store: SavedTripStore? = nil) async throws -> BoardModel {
        let saved: SavedTripStore
        if let store {
            saved = store
        } else {
            saved = try await temporaryStore([trip])
        }
        return BoardModel(trip: trip, timetable: timetable, store: saved, now: clock.read)
    }

    @Test func loadsTheNextJourneys() async throws {
        let model = try await model(trainTrip)
        #expect(model.phase == .loading)
        #expect(model.journeys.isEmpty)

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.journeys.count == BoardModel.pageSize)
        #expect(BoardModel.pageSize == 10)
        #expect(model.journeys[0].departure == adelaide(2027, 1, 5, 10, 15))
        #expect(model.journeys[0].arrival == adelaide(2027, 1, 5, 10, 35))
        #expect(model.journeys[1].departure == adelaide(2027, 1, 5, 10, 30))
        // Between two stations every journey is one direct train.
        #expect(model.journeys.allSatisfy { $0.legs.count == 1 && $0.changes == 0 })
        #expect(model.journeys[0].rides[0].route == PreviewTimetable.trainRoute)
        #expect(model.journeys[0].rides[0].boardStop.id == PreviewTimetable.city.id)
        #expect(model.routeSummary == "All routes")
    }

    @Test func asksForJourneysFromNowWithTheTripsRouteFilter() async throws {
        let timetable = FakeTimetable()
        let busTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange, routeFilter: ["B1"])
        let model = try await model(busTrip, timetable)

        await model.load()

        #expect(
            await timetable.log.journeyRequests == [JourneyRequest(options: JourneyOptions(routes: ["B1"]), after: clock.now, limit: BoardModel.pageSize)])
        #expect(model.journeys.count == BoardModel.pageSize)
        #expect(model.rides.allSatisfy { $0.route.id == "B1" })
        #expect(model.routeSummary == "Route B1")

        // No filter means every journey, with up to three changes.
        let unfiltered = FakeTimetable()
        let other = try await self.model(trainTrip, unfiltered)
        await other.load()
        #expect(await unfiltered.log.journeyRequests == [JourneyRequest(options: JourneyOptions(maxChanges: 3, routes: nil), after: clock.now, limit: 10)])
    }

    @Test func aTripBetweenABusStopAndAStationListsJourneysWithAChange() async throws {
        let trip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.city)
        let model = try await model(trip)

        await model.load()

        // The 10:15 bus, a walk to Hilltop Station, the 10:45 train.
        #expect(model.journeys.count == BoardModel.pageSize)
        let first = model.journeys[0]
        #expect(first.changes == 1)
        #expect(first.departure == adelaide(2027, 1, 5, 10, 15))
        #expect(first.arrival == adelaide(2027, 1, 5, 11, 5))
        #expect(JourneySummary(first).steps == [.ride(PreviewTimetable.busRoute), .walk(metres: 150), .ride(PreviewTimetable.trainRoute)])
        // Every ride on screen can be reached, in order, for live times.
        #expect(model.rides.count == 2 * BoardModel.pageSize)
        #expect(Array(model.rides.prefix(2)) == first.rides)
        #expect(model.rides.map(\.route.id).prefix(4) == ["B1", "HILL", "B1", "HILL"])
    }

    @Test func aRouteFilterKeepsADirectTripDirectAndEmptiesOneThatNeedsAChange() async throws {
        // With a filter the timetable returns direct services only. Here the
        // saved route still runs between the stops but has nothing left to list.
        let trip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange, routeFilter: ["B1"])
        let model = try await model(trip, FakeTimetable(routeList: [PreviewTimetable.busRoute], journeyList: []))

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.journeys.isEmpty)
        #expect(model.emptyReason == .noDirectServices)
    }

    @Test func aFilterOnATripWithNoDirectRouteSaysTheSavedRoutesAreGone() async throws {
        // No direct route joins a bus stop and a station, so a filter saved for
        // that pair names routes that do not run there.
        let trip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.city, routeFilter: ["B1"])
        let model = try await model(trip)

        await model.load()

        #expect(model.journeys.isEmpty)
        #expect(model.emptyReason == .savedRoutesGone)
    }

    @Test func aFilterThatMatchesNothingGivesAnEmptyBoard() async throws {
        // The preview's train trips only run on route HILL.
        var trip = trainTrip
        trip.routeFilter = ["GLNELG"]
        let model = try await model(trip)

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.journeys.isEmpty)
        #expect(!model.canShowMore)
        // The board can say why: none of the saved routes runs here any more.
        #expect(model.savedRoutesAreGone)
        #expect(model.emptyReason == .savedRoutesGone)
    }

    @Test func savedRoutesThatStillRunAreNotReportedGone() async throws {
        var trip = trainTrip
        trip.routeFilter = [PreviewTimetable.trainRoute.id, "GLNELG"]
        let filtered = try await model(trip)
        await filtered.load()
        #expect(!filtered.savedRoutesAreGone)

        let unfiltered = try await model(trainTrip)
        await unfiltered.load()
        #expect(!unfiltered.savedRoutesAreGone)
    }

    @Test func reloadsOnceTheFirstJourneyHasGone() async throws {
        let timetable = FakeTimetable()
        let model = try await model(trainTrip, timetable)
        await model.load()
        #expect(model.journeys.first?.departure == adelaide(2027, 1, 5, 10, 15))

        // Still to come, or leaving this very second: nothing to do.
        clock.now = adelaide(2027, 1, 5, 10, 14, 59)
        await model.refreshIfFirstDeparted()
        clock.now = adelaide(2027, 1, 5, 10, 15)
        await model.refreshIfFirstDeparted()
        #expect(model.journeys.first?.departure == adelaide(2027, 1, 5, 10, 15))
        #expect(await timetable.log.journeyRequests.count == 1)

        // Gone: the list is fetched again from the new time.
        clock.now = adelaide(2027, 1, 5, 10, 15, 1)
        await model.refreshIfFirstDeparted()

        #expect(model.phase == .loaded)
        #expect(model.journeys.first?.departure == adelaide(2027, 1, 5, 10, 30))
        #expect(model.journeys.count == BoardModel.pageSize)
        #expect(await timetable.log.journeyRequests.last?.after == clock.now)
        #expect(await timetable.log.journeyRequests.count == 2)
    }

    @Test func aJourneyThatStartsWithAWalkHasGoneOnceTheWalkShouldHaveStarted() async throws {
        // From the interchange the journey is a walk to Hilltop Station and
        // then the 10:15 train, so you set off at 10:12:30.
        let timetable = FakeTimetable()
        let trip = SavedTrip(origin: PreviewTimetable.interchange, destination: PreviewTimetable.city)
        let model = try await model(trip, timetable)
        await model.load()
        #expect(model.journeys.first?.departure == adelaide(2027, 1, 5, 10, 12, 30))
        #expect(model.journeys.first?.rides.first?.departure == adelaide(2027, 1, 5, 10, 15))

        clock.now = adelaide(2027, 1, 5, 10, 12, 30)
        await model.refreshIfFirstDeparted()
        #expect(await timetable.log.journeyRequests.count == 1)

        // Too late to walk there, though the train has not left yet.
        clock.now = adelaide(2027, 1, 5, 10, 12, 31)
        await model.refreshIfFirstDeparted()

        #expect(await timetable.log.journeyRequests.count == 2)
        #expect(model.journeys.first?.departure == adelaide(2027, 1, 5, 10, 27, 30))
    }

    @Test func journeysThatHaveGoneAreDroppedFromAShortList() async throws {
        let list = [JourneyFixtures.direct(at: adelaide(2027, 1, 5, 10, 5)), JourneyFixtures.busWalkTrain(busAt: adelaide(2027, 1, 5, 10, 20))]
        let model = try await model(trainTrip, FakeTimetable(journeyList: list))
        await model.load()
        #expect(model.journeys.count == 2)

        clock.now = adelaide(2027, 1, 5, 10, 6)
        await model.refreshIfFirstDeparted()

        #expect(model.journeys == [list[1]])
    }

    @Test func pullToRefreshFetchesFromTheNewTime() async throws {
        let model = try await model(trainTrip)
        await model.load()

        clock.now = adelaide(2027, 1, 5, 11, 40)
        await model.load()

        #expect(model.journeys.first?.departure == adelaide(2027, 1, 5, 11, 45))
    }

    @Test func errorState() async throws {
        let model = try await model(trainTrip, PreviewTimetable(failure: .corruptBundle("bad page")))

        await model.load()

        #expect(model.phase == .failed(message: "The timetable file is damaged. Download it again."))
        #expect(model.journeys.isEmpty)
        #expect(model.rides.isEmpty)
        #expect(!model.canShowMore)
    }

    @Test func recoversWhenANewTimetableIsInstalled() async throws {
        let model = try await model(trainTrip, PreviewTimetable(failure: .corruptBundle("bad page")))
        await model.load()

        await model.use(timetable: PreviewTimetable())

        #expect(model.phase == .loaded)
        #expect(model.journeys.count == BoardModel.pageSize)
    }

    @Test func noMoreJourneys() async throws {
        let model = try await model(trainTrip, FakeTimetable(journeyList: [JourneyFixtures.direct(at: adelaide(2027, 1, 5, 9, 0))]))

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.journeys.isEmpty)
        // No route filter: there may have been journeys with changes too.
        #expect(model.emptyReason == .noJourneys)

        // With a filter the board only ever listed direct services.
        var filtered = trainTrip
        filtered.routeFilter = [PreviewTimetable.trainRoute.id]
        let direct = try await self.model(filtered, FakeTimetable(journeyList: []))
        await direct.load()
        #expect(direct.journeys.isEmpty)
        #expect(direct.emptyReason == .noDirectServices)
    }

    @Test func showingMoreSaysSoWhileTheJourneysAreBeingFound() async throws {
        let gate = SearchGate()
        let model = try await model(trainTrip, FakeTimetable(journeyGate: gate))
        await model.load()
        #expect(!model.isShowingMore)

        await gate.close()
        let more = Task { await model.showMore() }
        #expect(await settled { await gate.waiting == 1 })
        // Still the first page, with the wait showing.
        #expect(model.isShowingMore)
        #expect(model.journeys.count == 10)
        // A second tap meanwhile asks for nothing more.
        await model.showMore()
        #expect(await gate.waiting == 1)

        await gate.open()
        await more.value
        #expect(!model.isShowingMore)
        #expect(model.journeys.count == 20)
        #expect(model.canShowMore)
    }

    @Test func showMoreAsksForAnotherPage() async throws {
        let timetable = FakeTimetable()
        let model = try await model(trainTrip, timetable)
        await model.load()
        #expect(model.canShowMore)

        await model.showMore()

        #expect(model.journeys.count == 20)
        #expect(await timetable.log.journeyRequests.map(\.limit) == [10, 20])
        await model.showMore()
        #expect(model.journeys.count == 30)
        #expect(await timetable.log.journeyRequests.last?.limit == 30)

        // A short list means the timetable has nothing later.
        let short = try await self.model(trainTrip, FakeTimetable(journeyList: [JourneyFixtures.direct(at: adelaide(2027, 1, 5, 10, 20))]))
        await short.load()
        #expect(!short.canShowMore)
        await short.showMore()
        #expect(short.journeys.count == 1)
    }

    @Test func reverseKeepsTheCollectionTheTripIsInNow() async throws {
        let busTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange)
        let store = try await temporaryStore([busTrip])
        let model = try await model(busTrip, FakeTimetable(), store: store)
        await model.load()
        // The trips list, on screen beside the board, files the trip.
        try await store.setCollection("Work", forTrip: busTrip.id)

        var told: [SavedTrip] = []
        await model.reverse { told.append($0) }

        let stored = await store.all()
        #expect(stored.count == 1)
        #expect(stored.first?.origin == PreviewTimetable.interchange)
        #expect(stored.first?.collection == "Work")
        #expect(model.trip.collection == "Work")
        #expect(told == stored)
    }

    @Test func reverseSwapsTheTripInPlace() async throws {
        let busTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange, routeFilter: ["B1"])
        let store = try await temporaryStore([trainTrip, busTrip])
        let timetable = FakeTimetable()
        let model = try await model(busTrip, timetable, store: store)
        await model.load()
        await model.showMore()

        await model.reverse()

        #expect(model.trip.id == busTrip.id)
        #expect(model.trip.origin == PreviewTimetable.interchange)
        #expect(model.trip.destination == PreviewTimetable.kingStreet)
        #expect(model.trip.routeFilter == nil)
        #expect(model.routeSummary == "All routes")
        #expect(model.phase == .loaded)
        #expect(model.journeys.first?.rides.first?.boardStop.id == PreviewTimetable.interchange.id)
        #expect(model.journeys.first?.rides.first?.headsign == PreviewTimetable.kingStreet.name)
        // The filter is dropped with the direction, and paging starts again.
        #expect(await timetable.log.journeyRequests.last == JourneyRequest(options: JourneyOptions(), after: clock.now, limit: BoardModel.pageSize))

        // Saved in the same position, with the same id.
        let saved = await store.all()
        #expect(saved.map(\.id) == [trainTrip.id, busTrip.id])
        #expect(saved[1] == busTrip.reversed())

        await model.reverse()
        #expect(model.trip.origin == PreviewTimetable.kingStreet)
        #expect(await store.all()[1].origin == PreviewTimetable.kingStreet)
    }

    @Test func reversingATripThatNeedsAChangePlansTheWayBack() async throws {
        let trip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.city)
        let model = try await model(trip)
        await model.load()

        await model.reverse()

        // The train to Hilltop Station, the walk, then the bus.
        let first = try #require(model.journeys.first)
        #expect(JourneySummary(first).steps == [.ride(PreviewTimetable.trainRoute), .walk(metres: 150), .ride(PreviewTimetable.busRoute)])
        #expect(first.rides.first?.boardStop.id == PreviewTimetable.city.id)
        #expect(first.rides.last?.alightStop.id == PreviewTimetable.kingStreet.id)
    }

    @Test func aReverseThatCannotBeSavedLeavesTheTripAlone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "torrens-ui-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store = SavedTripStore(fileURL: folder.appending(path: "saved-trips.json"))
        try await store.add(trainTrip)
        let model = try await model(trainTrip, store: store)
        await model.load()

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await model.reverse()

        #expect(model.errorMessage != nil)
        #expect(model.trip == trainTrip)
        #expect(model.journeys.count == BoardModel.pageSize)
    }
}

@Suite struct BoardSectionTests {
    @Test func todayHasNoHeaderAndLaterDaysDo() {
        let now = adelaide(2027, 1, 5, 23, 20)
        let list = [
            JourneyFixtures.direct(at: adelaide(2027, 1, 5, 23, 30)),
            JourneyFixtures.busWalkTrain(busAt: adelaide(2027, 1, 5, 23, 50)),
            // Belongs to the 5th's service day, but leaves after midnight.
            JourneyFixtures.direct(at: adelaide(2027, 1, 6, 0, 20)),
            JourneyFixtures.direct(at: adelaide(2027, 1, 6, 5, 40)),
            JourneyFixtures.direct(at: adelaide(2027, 1, 7, 5, 40)),
        ]

        let sections = BoardSection.sections(for: list, now: now, locale: australia)

        #expect(sections.map(\.header) == [nil, "Tomorrow", "Thursday"])
        #expect(sections.map(\.id) == [20270105, 20270106, 20270107])
        #expect(sections.map { $0.rows.map(\.index) } == [[0, 1], [2, 3], [4]])
        #expect(sections[1].rows[0].journey == list[2])
        #expect(sections[0].rows.map(\.id) == [list[0].id, list[1].id])
    }

    @Test func aJourneyIsFiledUnderTheDayYouSetOffNotTheDayItsFirstRideLeaves() {
        // The walk starts at 23:59:30; the train leaves at 00:02 the next day.
        let list = [JourneyFixtures.walkThenTrain(trainAt: adelaide(2027, 1, 6, 0, 2)), JourneyFixtures.direct(at: adelaide(2027, 1, 6, 0, 20))]

        let sections = BoardSection.sections(for: list, now: adelaide(2027, 1, 5, 23, 40), locale: australia)

        #expect(sections.map(\.header) == [nil, "Tomorrow"])
        #expect(sections.map { $0.rows.map(\.index) } == [[0], [1]])
    }

    @Test func headersFollowTheClockPastMidnight() {
        let list = [JourneyFixtures.direct(at: adelaide(2027, 1, 6, 0, 20)), JourneyFixtures.direct(at: adelaide(2027, 1, 6, 5, 40))]

        let before = BoardSection.sections(for: list, now: adelaide(2027, 1, 5, 23, 59), locale: australia)
        #expect(before.map(\.header) == ["Tomorrow"])

        let after = BoardSection.sections(for: list, now: adelaide(2027, 1, 6, 0, 1), locale: australia)
        #expect(after.map(\.header) == [nil])
        #expect(after.first?.rows.map(\.index) == [0, 1])
    }

    @Test func aDepartureLeftBehindByMidnightJoinsToday() {
        let list = [JourneyFixtures.direct(at: adelaide(2027, 1, 5, 23, 59)), JourneyFixtures.direct(at: adelaide(2027, 1, 6, 0, 10))]

        let sections = BoardSection.sections(for: list, now: adelaide(2027, 1, 6, 0, 0, 30), locale: australia)

        #expect(sections.count == 1)
        #expect(sections.first?.header == nil)
    }

    @Test func emptyListHasNoSections() {
        #expect(BoardSection.sections(for: [], now: adelaide(2027, 1, 5, 9, 0)).isEmpty)
    }
}
