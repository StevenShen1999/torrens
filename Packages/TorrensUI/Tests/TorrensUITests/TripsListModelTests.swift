import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

@MainActor
@Suite struct TripsListModelTests {
    private let trainTrip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop)
    private let busTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange, routeFilter: ["B1"])
    private let midwayTrip = SavedTrip(origin: PreviewTimetable.midway, destination: PreviewTimetable.city)
    private let clock = TestClock(adelaide(2027, 1, 5, 9, 0))

    private func session(
        _ timetable: any TimetableQuerying = PreviewTimetable(),
        updater: any BundleUpdating = PreviewUpdater(),
        opening next: any TimetableQuerying = PreviewTimetable()
    ) -> TimetableSession {
        TimetableSession(timetable: timetable, updater: updater) { _ in next }
    }

    @Test func listsSavedTripsInOrder() async throws {
        let store = try await temporaryStore([trainTrip, busTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        #expect(!model.hasLoaded)

        await model.load()

        #expect(model.hasLoaded)
        #expect(model.rows.map(\.id) == [trainTrip.id, busTrip.id])
        #expect(model.rows.map(\.subtitle) == ["All routes", "Route B1"])
        #expect(model.rows.map(\.mode) == [.train, .bus])
        #expect(model.rows.allSatisfy { $0.isAvailable })
        #expect(model.expiredOn == nil)
    }

    @Test func aTripWhoseEndsShareNoModeShowsBoth() async throws {
        // A bus stop to a station takes a bus and a train.
        let mixed = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.city)
        let back = SavedTrip(origin: PreviewTimetable.hilltop, destination: PreviewTimetable.interchange)
        // City Station has trains and coaches; trains serve both ends.
        let store = try await temporaryStore([mixed, back, trainTrip, busTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)

        await model.load()

        #expect(model.rows.map(\.modes) == [[.bus, .train], [.train, .bus], [.train], [.bus]])
        // The first mode is the one a single icon would show.
        #expect(model.rows.map(\.mode) == [.bus, .train, .train, .bus])
        #expect(model.rows.map(\.subtitle) == ["All routes", "All routes", "All routes", "Route B1"])
        #expect(model.rows.allSatisfy { $0.isAvailable })
    }

    @Test func anUnavailableTripKeepsItsModes() async throws {
        let closed = Place(id: 999, name: "Old Depot", modes: .bus)
        let store = try await temporaryStore([SavedTrip(origin: closed, destination: PreviewTimetable.city)])
        let model = TripsListModel(session: session(), store: store, now: clock.read)

        await model.load()

        #expect(model.rows.map(\.isAvailable) == [false])
        #expect(model.rows.first?.modes == [.bus, .train])
    }

    @Test func emptyUntilATripIsAdded() async throws {
        let store = try await temporaryStore()
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()
        #expect(model.hasLoaded)
        #expect(model.rows.isEmpty)

        // Adding goes through the editor, which writes to the same store.
        let editor = TripEditorModel(timetable: PreviewTimetable(), store: store, now: clock.read)
        await editor.chooseOrigin(PreviewTimetable.city)
        await editor.chooseDestination(PreviewTimetable.hilltop)
        #expect(await editor.save())
        await model.load()

        #expect(model.rows.count == 1)
        #expect(model.rows.first?.trip.origin == PreviewTimetable.city)
        #expect(model.rows.first?.trip.destination == PreviewTimetable.hilltop)
        #expect(model.rows.first?.trip.createdAt == clock.now)
    }

    @Test func subtitleNamesFilteredRoutesByShortName() async throws {
        let routes = [
            RouteInfo(id: "route-7", shortName: "B1", longName: "All stops", mode: .bus),
            RouteInfo(id: "route-8", shortName: "B1X", longName: "Express", mode: .bus),
        ]
        var trip = busTrip
        trip.routeFilter = ["route-8", "route-7"]
        let store = try await temporaryStore([trip])
        let model = TripsListModel(session: session(FakeTimetable(routeList: routes)), store: store, now: clock.read)

        await model.load()

        #expect(model.rows.first?.subtitle == "Routes B1, B1X")
    }

    @Test func deletingRemovesTheTripFromTheListAndTheStore() async throws {
        let store = try await temporaryStore([trainTrip, busTrip, midwayTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        let saving = model.delete(at: [1], in: model.sections[0])
        // The row goes at once; saving follows.
        #expect(model.rows.map(\.id) == [trainTrip.id, midwayTrip.id])
        await saving.value

        #expect(await store.all().map(\.id) == [trainTrip.id, midwayTrip.id])
        await model.load()
        #expect(model.rows.map(\.id) == [trainTrip.id, midwayTrip.id])
    }

    @Test func reorderingMovesTheTripInTheListAndTheStore() async throws {
        let store = try await temporaryStore([trainTrip, busTrip, midwayTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        // Drag the first trip to the end.
        let saving = model.move(fromOffsets: [0], toOffset: 3, in: model.sections[0])
        #expect(model.rows.map(\.id) == [busTrip.id, midwayTrip.id, trainTrip.id])
        await saving.value

        #expect(await store.all().map(\.id) == [busTrip.id, midwayTrip.id, trainTrip.id])
    }

    @Test func reversingOnTheBoardShowsInTheList() async throws {
        let store = try await temporaryStore([busTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()
        let board = BoardModel(trip: model.rows[0].trip, timetable: PreviewTimetable(), store: store, now: clock.read)

        await board.reverse()
        await model.load()

        #expect(model.rows.map(\.id) == [busTrip.id])
        #expect(model.rows.first?.trip.origin == PreviewTimetable.interchange)
        #expect(model.rows.first?.trip.destination == PreviewTimetable.kingStreet)
        // The route filter is dropped: routes often differ by direction.
        #expect(model.rows.first?.subtitle == "All routes")
    }

    @Test func aTripWhoseStopIsGoneIsShownAsUnavailable() async throws {
        let closed = Place(id: 999, name: "Old Depot", modes: .bus)
        let goneOrigin = SavedTrip(origin: closed, destination: PreviewTimetable.interchange)
        let goneDestination = SavedTrip(origin: PreviewTimetable.kingStreet, destination: closed, routeFilter: ["B1"])
        let store = try await temporaryStore([goneOrigin, trainTrip, goneDestination])
        let model = TripsListModel(session: session(), store: store, now: clock.read)

        await model.load()

        #expect(model.rows.map(\.isAvailable) == [false, true, false])
        #expect(model.rows[0].subtitle == TripRow.unavailableSubtitle)
        #expect(model.rows[2].subtitle == TripRow.unavailableSubtitle)
        // Still listed under its saved names, and still deletable.
        #expect(model.rows[0].trip.origin.name == "Old Depot")
        await model.delete(at: [0], in: model.sections[0]).value
        #expect(await store.all().map(\.id) == [trainTrip.id, goneDestination.id])
    }

    @Test func placesAreRefreshedFromTheTimetable() async throws {
        var renamed = PreviewTimetable.city
        renamed.name = "City Railway Station (old name)"
        let store = try await temporaryStore([SavedTrip(origin: renamed, destination: PreviewTimetable.hilltop)])
        let model = TripsListModel(session: session(), store: store, now: clock.read)

        await model.load()

        #expect(model.rows.first?.trip.origin == PreviewTimetable.city)
    }

    @Test func anUnreadableTimetableDoesNotHideTrips() async throws {
        let store = try await temporaryStore([trainTrip, busTrip])
        let model = TripsListModel(session: session(PreviewTimetable(failure: .corruptBundle("bad page"))), store: store, now: clock.read)

        await model.load()

        #expect(model.rows.map(\.id) == [trainTrip.id, busTrip.id])
        #expect(model.rows.allSatisfy { $0.isAvailable })
        #expect(model.rows.map(\.subtitle) == ["All routes", "Route B1"])
        #expect(model.expiredOn == nil)
    }

    @Test func warnsOnceTheTimetableHasEndedInAdelaide() async throws {
        let store = try await temporaryStore([trainTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)

        // PreviewTimetable is valid to 30 April 2027. Its last day still counts.
        clock.now = adelaide(2027, 4, 30, 23, 59)
        await model.load()
        #expect(model.expiredOn == nil)

        clock.now = adelaide(2027, 5, 1, 0, 1)
        await model.load()
        #expect(model.expiredOn == ServiceDate(yyyymmdd: 20270430))
    }

    @Test func updateAvailableThenInstalledSwitchesTheList() async throws {
        // The new timetable no longer has Midway Station.
        let next = PreviewTimetable(places: [PreviewTimetable.city, PreviewTimetable.hilltop])
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 2_400_000))
        let session = session(updater: updater, opening: next)
        let store = try await temporaryStore([trainTrip, midwayTrip])
        let model = TripsListModel(session: session, store: store, now: clock.read)

        await model.load()
        await session.check()
        #expect(session.update == .available(feedVersion: 9002, bytes: 2_400_000))
        #expect(model.rows.map(\.isAvailable) == [true, true])

        await session.install()
        await model.load()

        #expect(session.update == .installed)
        #expect(await updater.installCount == 1)
        #expect(model.rows.map(\.isAvailable) == [true, false])
    }

    @Test func aFailedUpdateCheckLeavesTheListAlone() async throws {
        let session = session(updater: PreviewUpdater(failure: .download("No connection.")))
        let store = try await temporaryStore([trainTrip])
        let model = TripsListModel(session: session, store: store, now: clock.read)

        await model.load()
        await session.checkQuietly()

        #expect(session.update == .idle)
        #expect(model.rows.map(\.id) == [trainTrip.id])
        #expect(model.errorMessage == nil)
    }

    @Test func aChangeThatCannotBeSavedIsReportedAndUndone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "torrens-ui-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store = SavedTripStore(fileURL: folder.appending(path: "saved-trips.json"))
        try await store.add(trainTrip)
        try await store.add(busTrip)
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        // Make the folder read-only so the next save fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await model.delete(at: [0], in: model.sections[0]).value

        #expect(model.errorMessage != nil)
        #expect(model.rows.map(\.id) == [trainTrip.id, busTrip.id])
    }

    // MARK: Collections

    @Test func withoutCollectionsTheListIsOneSection() async throws {
        let store = try await temporaryStore([trainTrip, busTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        #expect(model.collections.isEmpty)
        #expect(model.sections.map(\.name) == [nil])
        #expect(model.sections[0].rows.map(\.id) == [trainTrip.id, busTrip.id])
    }

    @Test func tripsInACollectionAreListedUnderItsNameAfterTheOthers() async throws {
        let store = try await temporaryStore([trainTrip, busTrip, midwayTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        await model.setCollection(" Work ", for: trainTrip.id).value
        await model.setCollection("Weekend", for: midwayTrip.id).value

        #expect(model.collections == ["Weekend", "Work"])
        #expect(model.sections.map(\.name) == [nil, "Weekend", "Work"])
        #expect(model.sections.map { $0.rows.map(\.id) } == [[busTrip.id], [midwayTrip.id], [trainTrip.id]])
        // Rows are numbered down the list as it is shown.
        #expect(model.sections.map(\.firstIndex) == [0, 1, 2])
        // Saved, in the order the trips were saved in.
        #expect(await store.all().map(\.collection) == ["Work", nil, "Weekend"])

        // A fresh list reads the same.
        let again = TripsListModel(session: session(), store: store, now: clock.read)
        await again.load()
        #expect(again.sections.map(\.name) == [nil, "Weekend", "Work"])
    }

    @Test func aNameInAnotherCaseIsTheSameCollection() async throws {
        let store = try await temporaryStore([trainTrip, busTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        await model.setCollection("Work", for: trainTrip.id).value
        await model.setCollection("work", for: busTrip.id).value

        #expect(model.collections == ["Work"])
        #expect(model.sections.map(\.name) == ["Work"])
        #expect(await store.all().map(\.collection) == ["Work", "Work"])
    }

    @Test func aCollectionIsMadeOfSeveralTripsAtOnce() async throws {
        let store = try await temporaryStore([trainTrip, busTrip, midwayTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        await model.makeCollection(" Work ", of: [trainTrip.id, midwayTrip.id]).value

        #expect(model.collections == ["Work"])
        #expect(model.sections.map(\.name) == [nil, "Work"])
        #expect(model.sections[1].rows.map(\.id) == [trainTrip.id, midwayTrip.id])
        #expect(await store.all().map(\.collection) == ["Work", nil, "Work"])
    }

    @Test func makingACollectionUnderANameInUseAddsToThatOne() async throws {
        let store = try await temporaryStore([trainTrip, busTrip, midwayTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()
        await model.setCollection("Work", for: trainTrip.id).value
        await model.setCollection("Weekend", for: busTrip.id).value

        // Another case, and a trip that is in another collection now.
        await model.makeCollection("work", of: [busTrip.id, midwayTrip.id]).value

        #expect(model.collections == ["Work"])
        #expect(await store.all().map(\.collection) == ["Work", "Work", "Work"])
    }

    @Test func aCollectionNeedsANameAndATrip() async throws {
        let store = try await temporaryStore([trainTrip, busTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()

        await model.makeCollection("   ", of: [trainTrip.id]).value
        await model.makeCollection(nil, of: [trainTrip.id]).value
        await model.makeCollection("Work", of: []).value
        await model.makeCollection("Work", of: [UUID()]).value

        #expect(model.collections.isEmpty)
        #expect(await store.all().allSatisfy { $0.collection == nil })
        #expect(!model.isCollectionName("  "))
        #expect(model.isCollectionName(" Work "))
    }

    @Test func aTripLeavesItsCollectionAndTheLastOneOutEndsIt() async throws {
        let store = try await temporaryStore([trainTrip, busTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()
        await model.setCollection("Work", for: trainTrip.id).value
        await model.setCollection("Work", for: busTrip.id).value

        await model.setCollection(nil, for: trainTrip.id).value
        #expect(model.sections.map(\.name) == [nil, "Work"])
        await model.setCollection("   ", for: busTrip.id).value
        #expect(model.collections.isEmpty)
        #expect(model.sections.map(\.name) == [nil])
        #expect(await store.all().allSatisfy { $0.collection == nil })
    }

    @Test func renamingMergingAndRemovingACollectionKeepsItsTrips() async throws {
        let store = try await temporaryStore([trainTrip, busTrip, midwayTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()
        await model.setCollection("Work", for: trainTrip.id).value
        await model.setCollection("Work", for: busTrip.id).value
        await model.setCollection("Weekend", for: midwayTrip.id).value

        await model.renameCollection("Work", to: "Office").value
        #expect(model.collections == ["Office", "Weekend"])
        // Only the case changes.
        await model.renameCollection("Office", to: "office").value
        #expect(model.collections == ["office", "Weekend"])
        // Another collection's name joins the two, in that one's spelling.
        await model.renameCollection("office", to: "weekend").value
        #expect(model.collections == ["Weekend"])
        #expect(await store.all().map(\.collection) == ["Weekend", "Weekend", "Weekend"])

        await model.renameCollection("Weekend", to: nil).value
        #expect(model.collections.isEmpty)
        #expect(model.rows.map(\.id) == [trainTrip.id, busTrip.id, midwayTrip.id])
        #expect(await store.all().map(\.id) == [trainTrip.id, busTrip.id, midwayTrip.id])
    }

    @Test func deletingAndReorderingWorkWithinASection() async throws {
        let extra = SavedTrip(origin: PreviewTimetable.hilltop, destination: PreviewTimetable.city)
        let store = try await temporaryStore([trainTrip, busTrip, midwayTrip, extra])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()
        await model.setCollection("Work", for: busTrip.id).value
        await model.setCollection("Work", for: extra.id).value

        // Work lists the bus trip, then the extra one: swap them.
        let work = try #require(model.sections.first { $0.name == "Work" })
        #expect(work.rows.map(\.id) == [busTrip.id, extra.id])
        await model.move(fromOffsets: [0], toOffset: 2, in: work).value
        #expect(model.sections.map { $0.rows.map(\.id) } == [[trainTrip.id, midwayTrip.id], [extra.id, busTrip.id]])
        // The other trips keep their places in the saved order.
        #expect(await store.all().map(\.id) == [trainTrip.id, extra.id, midwayTrip.id, busTrip.id])

        // Delete the first of the trips in no collection.
        await model.delete(at: [0], in: model.sections[0]).value
        #expect(model.sections.map { $0.rows.map(\.id) } == [[midwayTrip.id], [extra.id, busTrip.id]])
        #expect(await store.all().map(\.id) == [extra.id, midwayTrip.id, busTrip.id])
    }

    @Test func reversingATripOnTheBoardKeepsItInItsCollection() async throws {
        let store = try await temporaryStore([trainTrip])
        let model = TripsListModel(session: session(), store: store, now: clock.read)
        await model.load()
        await model.setCollection("Work", for: trainTrip.id).value

        let board = BoardModel(trip: model.rows[0].trip, timetable: PreviewTimetable(), store: store, now: clock.read)
        await board.reverse()
        await model.load()
        #expect(model.rows[0].trip.origin == PreviewTimetable.hilltop)
        #expect(model.sections.map(\.name) == ["Work"])
    }
}
