import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

@MainActor
@Suite struct TripEditorModelTests {
    private let clock = TestClock(adelaide(2027, 1, 5, 9, 0))
    private let severalRoutes = [
        RouteInfo(id: "B1", shortName: "B1", longName: "City to Hilltop Interchange", mode: .bus, colorHex: "243E8C", textColorHex: "FFFFFF"),
        RouteInfo(id: "B1X", shortName: "B1X", longName: "City to Hilltop express", mode: .bus),
        RouteInfo(id: "S9", shortName: "S9", longName: "Hilltop High School", mode: .schoolBus),
    ]

    private func model(_ timetable: any TimetableQuerying = PreviewTimetable(), store: SavedTripStore) -> TripEditorModel {
        TripEditorModel(timetable: timetable, store: store, now: clock.read, debounce: .milliseconds(20))
    }

    // MARK: Step 1

    @Test func searchFindsOrigins() async throws {
        let model = model(store: try await temporaryStore())
        #expect(model.step == .origin)
        #expect(!model.canSave)

        model.updateSearchText("station")
        await model.searchTask?.value

        #expect(model.hasSearched)
        #expect(model.originResults == [PreviewTimetable.city, PreviewTimetable.midway, PreviewTimetable.hilltop])
    }

    @Test func searchWaitsForTypingToPause() async throws {
        let timetable = FakeTimetable()
        let model = model(timetable, store: try await temporaryStore())

        model.updateSearchText("K")
        model.updateSearchText("Ki")
        model.updateSearchText("King")
        #expect(model.originResults.isEmpty)
        await model.searchTask?.value

        // Only the text the user stopped on was looked up.
        #expect(await timetable.log.searches == ["King"])
        #expect(model.originResults == [PreviewTimetable.kingStreet])
    }

    @Test func searchByStopNumberAndNoMatches() async throws {
        let model = model(store: try await temporaryStore())

        model.updateSearchText("10305")
        await model.searchTask?.value
        #expect(model.originResults == [PreviewTimetable.interchange])

        model.updateSearchText("zzz")
        #expect(!model.hasSearched)
        await model.searchTask?.value
        #expect(model.hasSearched)
        #expect(model.originResults.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func clearingTheTextClearsTheResults() async throws {
        let timetable = FakeTimetable()
        let model = model(timetable, store: try await temporaryStore())
        model.updateSearchText("King")
        await model.searchTask?.value

        model.updateSearchText("  ")

        #expect(model.searchTask == nil)
        #expect(model.originResults.isEmpty)
        #expect(!model.hasSearched)
        #expect(await timetable.log.searches == ["King"])
    }

    @Test func searchFailureIsReported() async throws {
        let model = model(PreviewTimetable(failure: .corruptBundle("bad page")), store: try await temporaryStore())

        model.updateSearchText("City")
        await model.searchTask?.value

        #expect(model.originResults.isEmpty)
        #expect(model.errorMessage == "The timetable file is damaged. Download it again.")
    }

    // MARK: Step 2

    @Test func choosingAnOriginListsItsDestinations() async throws {
        let model = model(store: try await temporaryStore())
        model.updateSearchText("City")
        await model.searchTask?.value

        await model.chooseOrigin(PreviewTimetable.city)

        #expect(model.step == .destination)
        #expect(model.origin == PreviewTimetable.city)
        #expect(model.searchText.isEmpty)
        // Sorted by name, never the origin itself.
        #expect(model.destinations == [PreviewTimetable.hilltop, PreviewTimetable.midway])
        // With nothing typed the list is the places with a direct service.
        #expect(!model.isSearchingDestinations)
        #expect(model.destinationResults.isEmpty)
        #expect(!model.canSave)
    }

    @Test func typingSearchesEveryPlaceNotOnlyDirectOnes() async throws {
        let timetable = FakeTimetable()
        let model = model(timetable, store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        // Only the interchange has a direct bus from King St.
        #expect(model.destinations == [PreviewTimetable.interchange])

        model.updateSearchText("station")
        #expect(model.isSearchingDestinations)
        #expect(!model.hasSearched)
        await model.searchTask?.value

        // The stations need a change, and are offered all the same.
        #expect(model.hasSearched)
        #expect(model.destinationResults == [PreviewTimetable.city, PreviewTimetable.midway, PreviewTimetable.hilltop])
        #expect(await timetable.log.searches == ["station"])
        // The direct list is kept for when the field is cleared.
        #expect(model.destinations == [PreviewTimetable.interchange])
        #expect(model.originResults.isEmpty)

        model.updateSearchText("hill")
        await model.searchTask?.value
        #expect(model.destinationResults == [PreviewTimetable.hilltop, PreviewTimetable.interchange])

        model.updateSearchText("10100")
        await model.searchTask?.value
        #expect(model.destinationResults == [PreviewTimetable.city])
    }

    @Test func destinationSearchWaitsForTypingToPauseAndLeavesOutTheOrigin() async throws {
        let timetable = FakeTimetable()
        let model = model(timetable, store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)

        model.updateSearchText("K")
        model.updateSearchText("Ki")
        model.updateSearchText("King")
        await model.searchTask?.value

        #expect(await timetable.log.searches == ["King"])
        // The only match is where the trip starts.
        #expect(model.hasSearched)
        #expect(model.destinationResults.isEmpty)
        #expect(model.errorMessage == nil)

        // The origin cannot be chosen as the destination either.
        await model.chooseDestination(PreviewTimetable.kingStreet)
        #expect(model.step == .destination)
    }

    @Test func clearingTheDestinationSearchShowsTheDirectPlacesAgain() async throws {
        let timetable = FakeTimetable()
        let model = model(timetable, store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        model.updateSearchText("station")
        await model.searchTask?.value

        model.updateSearchText("")

        #expect(!model.isSearchingDestinations)
        #expect(model.searchTask == nil)
        #expect(model.destinationResults.isEmpty)
        #expect(!model.hasSearched)
        #expect(model.destinations == [PreviewTimetable.interchange])
        #expect(await timetable.log.searches == ["station"])
    }

    @Test func aDestinationSearchFailureIsReported() async throws {
        let store = try await temporaryStore()
        let model = TripEditorModel(
            timetable: PreviewTimetable(failure: .corruptBundle("bad page")), store: store, now: clock.read, debounce: .milliseconds(20))
        await model.chooseOrigin(PreviewTimetable.kingStreet)

        model.updateSearchText("City")
        await model.searchTask?.value

        #expect(model.destinationResults.isEmpty)
        #expect(model.errorMessage == "The timetable file is damaged. Download it again.")
    }

    @Test func aDestinationWithNoDirectServiceCanBeChosenAndSaved() async throws {
        // No route runs from King St to City Station: it takes a change.
        let store = try await temporaryStore()
        let model = model(FakeTimetable(routeList: []), store: store)
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        model.updateSearchText("City")
        await model.searchTask?.value
        #expect(model.destinationResults == [PreviewTimetable.city])

        await model.chooseDestination(PreviewTimetable.city)

        #expect(model.step == .review)
        #expect(model.destination == PreviewTimetable.city)
        #expect(model.routes.isEmpty)
        // No routes to choose between: the trip shows journeys with a change.
        #expect(model.needsChange)
        #expect(!model.showsRouteFilter)
        #expect(model.canSave)
        // The search is over.
        #expect(model.searchText.isEmpty)
        #expect(model.destinationResults.isEmpty)
        #expect(!model.isSearchingDestinations)

        #expect(await model.save())
        let saved = await store.all()
        #expect(saved.count == 1)
        #expect(saved.first?.origin == PreviewTimetable.kingStreet)
        #expect(saved.first?.destination == PreviewTimetable.city)
        #expect(saved.first?.routeFilter == nil)
    }

    @Test func aDestinationWithADirectServiceFoundBySearchingOffersItsRoutes() async throws {
        let model = model(FakeTimetable(routeList: severalRoutes), store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        model.updateSearchText("interchange")
        await model.searchTask?.value

        await model.chooseDestination(PreviewTimetable.interchange)

        #expect(!model.needsChange)
        #expect(model.showsRouteFilter)
        #expect(model.routes == severalRoutes)
        #expect(model.canSave)
    }

    @Test func aSearchStillRunningWhenADestinationIsChosenIsDropped() async throws {
        let model = model(FakeTimetable(routeList: []), store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        model.updateSearchText("station")
        let search = model.searchTask

        await model.chooseDestination(PreviewTimetable.city)
        await search?.value

        #expect(model.step == .review)
        #expect(model.destinationResults.isEmpty)
        #expect(!model.hasSearched)

        // Going back starts with an empty field and the direct places.
        model.clearDestination()
        #expect(model.step == .destination)
        #expect(model.searchText.isEmpty)
        #expect(!model.needsChange)
        #expect(model.destinations == [PreviewTimetable.interchange])
    }

    @Test func whetherATripNeedsAChangeIsNotKnownUntilTheRoutesAreRead() async throws {
        let model = model(PreviewTimetable(), store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.city)
        #expect(!model.needsChange)

        // The routes cannot be read: nothing is claimed, and nothing is saved.
        let broken = TripEditorModel(
            timetable: PreviewTimetable(failure: .corruptBundle("bad page")), store: try await temporaryStore(), now: clock.read, debounce: .milliseconds(20))
        await broken.chooseOrigin(PreviewTimetable.city)
        await broken.chooseDestination(PreviewTimetable.hilltop)
        #expect(broken.step == .review)
        #expect(!broken.needsChange)
        #expect(!broken.canSave)
        #expect(broken.errorMessage != nil)
    }

    @Test func changingTheOriginStartsAgain() async throws {
        let model = model(FakeTimetable(routeList: severalRoutes), store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        await model.chooseDestination(PreviewTimetable.interchange)
        model.toggle(severalRoutes[0])

        model.clearOrigin()

        #expect(model.step == .origin)
        #expect(model.origin == nil)
        #expect(model.destination == nil)
        #expect(model.destinations.isEmpty)
        #expect(model.routes.isEmpty)
        #expect(model.routeFilter == nil)
        #expect(!model.canSave)
    }

    // MARK: Step 3

    @Test func withOneRouteTheRouteStepIsSkipped() async throws {
        let store = try await temporaryStore()
        let model = model(store: store)
        await model.chooseOrigin(PreviewTimetable.city)

        await model.chooseDestination(PreviewTimetable.hilltop)

        #expect(model.step == .review)
        #expect(model.routes == [PreviewTimetable.trainRoute])
        #expect(!model.showsRouteFilter)
        #expect(model.canSave)

        #expect(await model.save())
        let saved = await store.all()
        #expect(saved.count == 1)
        #expect(saved.first?.origin == PreviewTimetable.city)
        #expect(saved.first?.destination == PreviewTimetable.hilltop)
        #expect(saved.first?.routeFilter == nil)
        #expect(saved.first?.createdAt == clock.now)
    }

    @Test func twoQuickSavesAddTheTripOnce() async throws {
        let store = try await temporaryStore()
        let model = model(store: store)
        await model.chooseOrigin(PreviewTimetable.city)
        await model.chooseDestination(PreviewTimetable.hilltop)

        async let first = model.save()
        async let second = model.save()
        let results = await [first, second]

        #expect(results.filter { $0 }.count == 1)
        #expect(await store.all().count == 1)
        // The sheet is closing; a later tap does nothing either.
        #expect(await model.save() == false)
        #expect(await store.all().count == 1)
    }

    @Test func withSeveralRoutesTheFilterDefaultsToAll() async throws {
        let store = try await temporaryStore()
        let model = model(FakeTimetable(routeList: severalRoutes), store: store)
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        await model.chooseDestination(PreviewTimetable.interchange)

        #expect(model.step == .review)
        #expect(model.showsRouteFilter)
        #expect(model.routes == severalRoutes)
        #expect(model.routeFilter == nil)
        #expect(model.canSave)

        #expect(await model.save())
        #expect(await store.all().first?.routeFilter == nil)
    }

    @Test func choosingRoutesSavesThemAsTheFilter() async throws {
        let store = try await temporaryStore()
        let model = model(FakeTimetable(routeList: severalRoutes), store: store)
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        await model.chooseDestination(PreviewTimetable.interchange)

        model.toggle(severalRoutes[0])
        #expect(model.routeFilter == ["B1"])
        #expect(model.isSelected(severalRoutes[0]))
        #expect(!model.isSelected(severalRoutes[1]))
        model.toggle(severalRoutes[1])
        #expect(model.routeFilter == ["B1", "B1X"])

        #expect(await model.save())
        #expect(await store.all().first?.routeFilter == ["B1", "B1X"])
    }

    @Test func choosingNoRouteMeansAll() async throws {
        let model = model(FakeTimetable(routeList: severalRoutes), store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        await model.chooseDestination(PreviewTimetable.interchange)

        model.toggle(severalRoutes[0])
        model.toggle(severalRoutes[0])
        #expect(model.routeFilter == nil)

        model.toggle(severalRoutes[2])
        #expect(model.routeFilter == ["S9"])
        model.selectAllRoutes()
        #expect(model.routeFilter == nil)
    }

    /// "All routes" also shows journeys with a change, so ticking every route
    /// is not the same thing and must not turn into it.
    @Test func choosingEveryRouteKeepsEachOneTicked() async throws {
        let store = try await temporaryStore()
        let model = model(FakeTimetable(routeList: severalRoutes), store: store)
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        await model.chooseDestination(PreviewTimetable.interchange)

        for route in severalRoutes { model.toggle(route) }

        let everyRoute = Set(severalRoutes.map(\.id))
        #expect(model.routeFilter == everyRoute)
        #expect(severalRoutes.allSatisfy(model.isSelected))

        // Unticking one leaves the others ticked.
        model.toggle(severalRoutes[0])
        #expect(model.routeFilter == everyRoute.subtracting([severalRoutes[0].id]))
        model.toggle(severalRoutes[0])

        #expect(await model.save())
        #expect(await store.all().first?.routeFilter == everyRoute)
    }

    @Test func changingTheDestinationResetsTheRoutes() async throws {
        let model = model(FakeTimetable(routeList: severalRoutes), store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.kingStreet)
        await model.chooseDestination(PreviewTimetable.interchange)
        model.toggle(severalRoutes[0])

        model.clearDestination()

        #expect(model.step == .destination)
        #expect(model.origin == PreviewTimetable.kingStreet)
        #expect(model.destinations == [PreviewTimetable.interchange])
        #expect(model.routeFilter == nil)
        #expect(!model.canSave)
    }

    // MARK: Save

    @Test func cannotSaveBeforeBothEndsAreChosen() async throws {
        let store = try await temporaryStore()
        let model = model(store: store)
        #expect(!(await model.save()))
        await model.chooseOrigin(PreviewTimetable.city)
        #expect(!(await model.save()))
        #expect(await store.all().isEmpty)
    }

    @Test func aSaveThatFailsIsReported() async throws {
        let model = model(store: unwritableStore())
        await model.chooseOrigin(PreviewTimetable.city)
        await model.chooseDestination(PreviewTimetable.hilltop)

        #expect(!(await model.save()))
        #expect(model.errorMessage != nil)
    }

    // MARK: Lines

    @Test func aLineNumberFindsTheLineAndPutsItFirst() async throws {
        let model = model(store: try await temporaryStore())

        model.updateSearchText("b1")
        await model.searchTask?.value

        #expect(model.lineResults == [PreviewTimetable.busRoute])
        #expect(model.linesComeFirst)
        #expect(!model.foundNothing)
        // No stop is called that, and the line is still something to show.
        #expect(model.originResults.isEmpty)
    }

    @Test func aNameThatAlsoNamesALineListsStopsFirst() async throws {
        let model = model(store: try await temporaryStore())

        // "Hilltop Station" and the interchange, and the line "Hilltop to City".
        model.updateSearchText("hilltop")
        await model.searchTask?.value

        #expect(model.originResults == [PreviewTimetable.hilltop, PreviewTimetable.interchange])
        #expect(model.lineResults.contains(PreviewTimetable.trainRoute))
        #expect(!model.linesComeFirst)
    }

    @Test func nothingFoundMeansNeitherStopsNorLines() async throws {
        let model = model(store: try await temporaryStore())
        model.updateSearchText("zzz")
        #expect(!model.foundNothing)
        await model.searchTask?.value
        #expect(model.lineResults.isEmpty)
        #expect(model.foundNothing)
    }

    @Test func openingALineListsItsStopsToStartFrom() async throws {
        let timetable = FakeTimetable()
        let model = model(timetable, store: try await temporaryStore())
        model.updateSearchText("hill")
        await model.searchTask?.value

        await model.open(PreviewTimetable.trainRoute)

        #expect(await timetable.log.lineRequests == ["HILL"])
        #expect(model.openLine?.route == PreviewTimetable.trainRoute)
        #expect(model.openLine?.isLoading == false)
        // A train line's stations, once.
        #expect(model.openLineDirections.map(\.headsign) == [""])
        #expect(model.openLineDirections[0].stops == [PreviewTimetable.city, PreviewTimetable.midway, PreviewTimetable.hilltop])

        // Picking one of them is picking an origin like any other.
        await model.chooseOrigin(PreviewTimetable.midway)
        #expect(model.origin == PreviewTimetable.midway)
        #expect(model.step == .destination)
        #expect(model.openLine == nil)
        #expect(model.lineResults.isEmpty)
        #expect(model.searchText.isEmpty)
    }

    @Test func aBusLineListsItsStopsByDirection() async throws {
        let model = model(store: try await temporaryStore())
        model.updateSearchText("B1")
        await model.searchTask?.value
        await model.open(PreviewTimetable.busRoute)

        #expect(model.openLineDirections.map(\.headsign) == [PreviewTimetable.interchange.name, PreviewTimetable.kingStreet.name])
        #expect(model.openLineDirections.map { $0.stops.map(\.id) } == [[301, 305], [305, 301]])
    }

    @Test func typingAgainOrGoingBackLeavesTheLine() async throws {
        let model = model(store: try await temporaryStore())
        model.updateSearchText("hill")
        await model.searchTask?.value
        await model.open(PreviewTimetable.trainRoute)

        model.closeLine()
        #expect(model.openLine == nil)
        // The results are still there to pick from.
        #expect(model.lineResults.contains(PreviewTimetable.trainRoute))

        await model.open(PreviewTimetable.trainRoute)
        model.updateSearchText("hillt")
        #expect(model.openLine == nil)
        await model.searchTask?.value
        #expect(model.originResults.contains(PreviewTimetable.hilltop))
    }

    @Test func aLineInTheDestinationStepLeavesOutTheOrigin() async throws {
        let model = model(store: try await temporaryStore())
        await model.chooseOrigin(PreviewTimetable.city)

        model.updateSearchText("HILL")
        await model.searchTask?.value
        #expect(model.lineResults.contains(PreviewTimetable.trainRoute))
        await model.open(PreviewTimetable.trainRoute)
        #expect(model.openLineDirections[0].stops == [PreviewTimetable.midway, PreviewTimetable.hilltop])

        await model.chooseDestination(PreviewTimetable.hilltop)
        #expect(model.destination == PreviewTimetable.hilltop)
        #expect(model.step == .review)
        #expect(model.openLine == nil)
        #expect(model.canSave)
    }

    @Test func aLineWhoseStopsCannotBeReadSaysSoAndGoesBack() async throws {
        let model = model(PreviewTimetable(failure: .corruptBundle("unreadable")), store: try await temporaryStore())
        await model.open(PreviewTimetable.trainRoute)
        #expect(model.openLine == nil)
        #expect(model.errorMessage != nil)
    }
}
