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

    @Test func loadsTheNextDepartures() async throws {
        let model = try await model(trainTrip)
        #expect(model.phase == .loading)
        #expect(model.departures.isEmpty)

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.departures.count == BoardModel.pageSize)
        #expect(model.departures[0].departure == adelaide(2027, 1, 5, 10, 15))
        #expect(model.departures[0].arrival == adelaide(2027, 1, 5, 10, 35))
        #expect(model.departures[1].departure == adelaide(2027, 1, 5, 10, 30))
        #expect(model.departures[0].route == PreviewTimetable.trainRoute)
        #expect(model.departures[0].boardStop.id == PreviewTimetable.city.id)
        #expect(model.routeSummary == "All routes")
    }

    @Test func asksTheTimetableFromNowWithTheTripsRouteFilter() async throws {
        let timetable = FakeTimetable()
        let busTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange, routeFilter: ["B1"])
        let model = try await model(busTrip, timetable)

        await model.load()

        #expect(await timetable.log.departureRequests == [DepartureRequest(routes: ["B1"], after: clock.now, limit: BoardModel.pageSize)])
        #expect(model.departures.count == BoardModel.pageSize)
        #expect(model.departures.allSatisfy { $0.route.id == "B1" })
        #expect(model.routeSummary == "Route B1")

        // No filter means every route.
        let unfiltered = FakeTimetable()
        let other = try await self.model(trainTrip, unfiltered)
        await other.load()
        #expect(await unfiltered.log.departureRequests.first?.routes == nil)
    }

    @Test func aFilterThatMatchesNothingGivesAnEmptyBoard() async throws {
        // The preview's train trips only run on route HILL.
        var trip = trainTrip
        trip.routeFilter = ["GLNELG"]
        let model = try await model(trip)

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.departures.isEmpty)
        #expect(!model.canShowMore)
        // The board can say why: none of the saved routes runs here any more.
        #expect(model.savedRoutesAreGone)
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

    @Test func filterKeepsOnlyTheChosenRoutes() async throws {
        let express = RouteInfo(id: "B1X", shortName: "B1X", longName: "Express", mode: .bus)
        let list = [
            departure(at: adelaide(2027, 1, 5, 10, 5), route: PreviewTimetable.busRoute),
            departure(at: adelaide(2027, 1, 5, 10, 10), route: express),
            departure(at: adelaide(2027, 1, 5, 10, 20), route: PreviewTimetable.busRoute),
        ]
        var trip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange, routeFilter: ["B1X"])
        let filtered = try await model(trip, FakeTimetable(departureList: list))
        await filtered.load()
        #expect(filtered.departures.map(\.route.id) == ["B1X"])

        trip.routeFilter = nil
        let all = try await model(trip, FakeTimetable(departureList: list))
        await all.load()
        #expect(all.departures.map(\.route.id) == ["B1", "B1X", "B1"])
    }

    @Test func reloadsOnceTheFirstDepartureHasGone() async throws {
        let timetable = FakeTimetable()
        let model = try await model(trainTrip, timetable)
        await model.load()
        #expect(model.departures.first?.departure == adelaide(2027, 1, 5, 10, 15))

        // Still to come, or leaving this very second: nothing to do.
        clock.now = adelaide(2027, 1, 5, 10, 14, 59)
        await model.refreshIfFirstDeparted()
        clock.now = adelaide(2027, 1, 5, 10, 15)
        await model.refreshIfFirstDeparted()
        #expect(model.departures.first?.departure == adelaide(2027, 1, 5, 10, 15))
        #expect(await timetable.log.departureRequests.count == 1)

        // Gone: the list is fetched again from the new time.
        clock.now = adelaide(2027, 1, 5, 10, 15, 1)
        await model.refreshIfFirstDeparted()

        #expect(model.phase == .loaded)
        #expect(model.departures.first?.departure == adelaide(2027, 1, 5, 10, 30))
        #expect(model.departures.count == BoardModel.pageSize)
        #expect(await timetable.log.departureRequests.last?.after == clock.now)
        #expect(await timetable.log.departureRequests.count == 2)
    }

    @Test func departedServicesAreDroppedFromAShortList() async throws {
        let list = [departure(at: adelaide(2027, 1, 5, 10, 5)), departure(at: adelaide(2027, 1, 5, 10, 20))]
        let model = try await model(trainTrip, FakeTimetable(departureList: list))
        await model.load()
        #expect(model.departures.count == 2)

        clock.now = adelaide(2027, 1, 5, 10, 6)
        await model.refreshIfFirstDeparted()

        #expect(model.departures.map(\.departure) == [adelaide(2027, 1, 5, 10, 20)])
    }

    @Test func pullToRefreshFetchesFromTheNewTime() async throws {
        let model = try await model(trainTrip)
        await model.load()

        clock.now = adelaide(2027, 1, 5, 11, 40)
        await model.load()

        #expect(model.departures.first?.departure == adelaide(2027, 1, 5, 11, 45))
    }

    @Test func errorState() async throws {
        let model = try await model(trainTrip, PreviewTimetable(failure: .corruptBundle("bad page")))

        await model.load()

        #expect(model.phase == .failed(message: "The timetable file is damaged. Download it again."))
        #expect(model.departures.isEmpty)
        #expect(!model.canShowMore)
    }

    @Test func recoversWhenANewTimetableIsInstalled() async throws {
        let model = try await model(trainTrip, PreviewTimetable(failure: .corruptBundle("bad page")))
        await model.load()

        await model.use(timetable: PreviewTimetable())

        #expect(model.phase == .loaded)
        #expect(model.departures.count == BoardModel.pageSize)
    }

    @Test func noMoreDirectServices() async throws {
        let model = try await model(trainTrip, FakeTimetable(departureList: [departure(at: adelaide(2027, 1, 5, 9, 0))]))

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.departures.isEmpty)
    }

    @Test func showMoreAsksForAnotherPage() async throws {
        let timetable = FakeTimetable()
        let model = try await model(trainTrip, timetable)
        await model.load()
        #expect(model.canShowMore)

        await model.showMore()

        #expect(model.departures.count == 2 * BoardModel.pageSize)
        #expect(await timetable.log.departureRequests.last?.limit == 2 * BoardModel.pageSize)

        // A short list means the timetable has nothing later.
        let short = try await self.model(trainTrip, FakeTimetable(departureList: [departure(at: adelaide(2027, 1, 5, 10, 20))]))
        await short.load()
        #expect(!short.canShowMore)
    }

    @Test func reverseSwapsTheTripInPlace() async throws {
        let busTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange, routeFilter: ["B1"])
        let store = try await temporaryStore([trainTrip, busTrip])
        let timetable = FakeTimetable()
        let model = try await model(busTrip, timetable, store: store)
        await model.load()

        await model.reverse()

        #expect(model.trip.id == busTrip.id)
        #expect(model.trip.origin == PreviewTimetable.interchange)
        #expect(model.trip.destination == PreviewTimetable.kingStreet)
        #expect(model.trip.routeFilter == nil)
        #expect(model.routeSummary == "All routes")
        #expect(model.phase == .loaded)
        #expect(model.departures.first?.boardStop.id == PreviewTimetable.interchange.id)
        #expect(model.departures.first?.headsign == PreviewTimetable.kingStreet.name)
        #expect(await timetable.log.departureRequests.last?.routes == nil)

        // Saved in the same position, with the same id.
        let saved = await store.all()
        #expect(saved.map(\.id) == [trainTrip.id, busTrip.id])
        #expect(saved[1] == busTrip.reversed())

        await model.reverse()
        #expect(model.trip.origin == PreviewTimetable.kingStreet)
        #expect(await store.all()[1].origin == PreviewTimetable.kingStreet)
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
        #expect(model.departures.count == BoardModel.pageSize)
    }
}

@Suite struct BoardSectionTests {
    @Test func todayHasNoHeaderAndLaterDaysDo() {
        let now = adelaide(2027, 1, 5, 23, 20)
        let list = [
            departure(at: adelaide(2027, 1, 5, 23, 30)),
            departure(at: adelaide(2027, 1, 5, 23, 50)),
            // Belongs to the 5th's service day, but leaves after midnight.
            departure(at: adelaide(2027, 1, 6, 0, 20)),
            departure(at: adelaide(2027, 1, 6, 5, 40)),
            departure(at: adelaide(2027, 1, 7, 5, 40)),
        ]

        let sections = BoardSection.sections(for: list, now: now, locale: australia)

        #expect(sections.map(\.header) == [nil, "Tomorrow", "Thursday"])
        #expect(sections.map(\.id) == [20270105, 20270106, 20270107])
        #expect(sections.map { $0.rows.map(\.index) } == [[0, 1], [2, 3], [4]])
        #expect(sections[1].rows[0].departure == list[2])
    }

    @Test func headersFollowTheClockPastMidnight() {
        let list = [departure(at: adelaide(2027, 1, 6, 0, 20)), departure(at: adelaide(2027, 1, 6, 5, 40))]

        let before = BoardSection.sections(for: list, now: adelaide(2027, 1, 5, 23, 59), locale: australia)
        #expect(before.map(\.header) == ["Tomorrow"])

        let after = BoardSection.sections(for: list, now: adelaide(2027, 1, 6, 0, 1), locale: australia)
        #expect(after.map(\.header) == [nil])
        #expect(after.first?.rows.map(\.index) == [0, 1])
    }

    @Test func aDepartureLeftBehindByMidnightJoinsToday() {
        let list = [departure(at: adelaide(2027, 1, 5, 23, 59)), departure(at: adelaide(2027, 1, 6, 0, 10))]

        let sections = BoardSection.sections(for: list, now: adelaide(2027, 1, 6, 0, 0, 30), locale: australia)

        #expect(sections.count == 1)
        #expect(sections.first?.header == nil)
    }

    @Test func emptyListHasNoSections() {
        #expect(BoardSection.sections(for: [], now: adelaide(2027, 1, 5, 9, 0)).isEmpty)
    }
}
