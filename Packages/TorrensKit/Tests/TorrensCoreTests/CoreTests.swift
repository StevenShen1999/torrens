import Foundation
import Testing
import TorrensFixtures

@testable import TorrensCore

private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

@Suite struct AdelaideCalendarTests {
    @Test func serviceDateRoundTrip() {
        let day = ServiceDate(yyyymmdd: 20270126)
        #expect(day == ServiceDate(year: 2027, month: 1, day: 26))
        #expect(day.yyyymmdd == 20270126)
        #expect(day.description == "2027-01-26")
        #expect(ServiceDate(yyyymmdd: 20261231) < ServiceDate(yyyymmdd: 20270101))
    }

    @Test func serviceDateUsesAdelaideTime() {
        // 14:00 UTC on 5 Jan is 00:30 on 6 Jan in Adelaide (UTC+10:30 in summer).
        #expect(AdelaideCalendar.serviceDate(for: utc(2027, 1, 5, 14, 0)) == ServiceDate(yyyymmdd: 20270106))
        #expect(AdelaideCalendar.serviceDate(for: utc(2027, 1, 5, 13, 0)) == ServiceDate(yyyymmdd: 20270105))
    }

    @Test func timetableTimeOnAnOrdinaryDay() {
        let day = ServiceDate(yyyymmdd: 20270105)
        // 07:00 ACDT = 20:30 UTC the day before.
        #expect(AdelaideCalendar.date(on: day, secondsIntoServiceDay: 7 * 3600) == utc(2027, 1, 4, 20, 30))
        // 24:10 on the 5th is 00:10 on the 6th.
        #expect(AdelaideCalendar.date(on: day, secondsIntoServiceDay: 24 * 3600 + 600) == utc(2027, 1, 5, 13, 40))
        #expect(AdelaideCalendar.secondsIntoServiceDay(of: utc(2027, 1, 4, 20, 30), on: day) == 7 * 3600)
    }

    @Test func timetableTimeWhenDaylightSavingEnds() {
        // Clocks go back at 03:00 on Sunday 4 April 2027. 08:00 must still be
        // 08:00 local (ACST, UTC+9:30) = 22:30 UTC on the 3rd.
        let day = ServiceDate(yyyymmdd: 20270404)
        #expect(AdelaideCalendar.date(on: day, secondsIntoServiceDay: 8 * 3600) == utc(2027, 4, 3, 22, 30))
    }

    @Test func weekdayIndexAndAddingDays() {
        #expect(AdelaideCalendar.weekdayIndex(of: ServiceDate(yyyymmdd: 20270104)) == 0)  // Monday
        #expect(AdelaideCalendar.weekdayIndex(of: ServiceDate(yyyymmdd: 20270110)) == 6)  // Sunday
        #expect(AdelaideCalendar.adding(days: 1, to: ServiceDate(yyyymmdd: 20270131)) == ServiceDate(yyyymmdd: 20270201))
        #expect(AdelaideCalendar.adding(days: -1, to: ServiceDate(yyyymmdd: 20270101)) == ServiceDate(yyyymmdd: 20261231))
        // Across the daylight-saving change.
        #expect(AdelaideCalendar.adding(days: 1, to: ServiceDate(yyyymmdd: 20270403)) == ServiceDate(yyyymmdd: 20270404))
    }
}

@Suite struct ModelTests {
    @Test func modeFromRouteType() {
        #expect(Mode(routeType: 0) == .tram)
        #expect(Mode(routeType: 2) == .train)
        #expect(Mode(routeType: 3) == .bus)
        #expect(Mode(routeType: 4) == .ferry)
        #expect(Mode(routeType: 701) == .coach)
        #expect(Mode(routeType: 712) == .schoolBus)
        #expect(Mode(routeType: 715) == .coach)
        // Other basic and extended types land on the nearest mode, as in the
        // pipeline's mode_bit.
        #expect([1, 5, 11, 12].map(Mode.init(routeType:)) == [.train, .tram, .bus, .train])
        #expect([109, 204, 401, 900, 1000, 1200].map(Mode.init(routeType:)) == [.train, .coach, .train, .tram, .ferry, .ferry])
        #expect(Mode.coach.set == ModeSet(rawValue: 16))
    }

    @Test func reversedTripKeepsIdentityAndDropsFilter() {
        let trip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop, routeFilter: ["HILL"])
        let back = trip.reversed()
        #expect(back.id == trip.id)
        #expect(back.origin == PreviewTimetable.hilltop)
        #expect(back.destination == PreviewTimetable.city)
        #expect(back.routeFilter == nil)
    }

    @Test func manifestDecodesThePublishedShape() throws {
        let manifest = try JSONDecoder().decode(BundleManifest.self, from: Data(contentsOf: Fixtures.manifest))
        #expect(manifest.schemaVersion == 2)
        #expect(manifest.feedVersion == 9001)
        #expect(manifest.validFrom == "2027-01-04")
        #expect(manifest.validTo == "2027-04-30")
        #expect(manifest.bundle.url == "torrens-9001.sqlite.xz")
        #expect(manifest.bundle.bytes == (try Data(contentsOf: Fixtures.miniBundleXZ)).count)
        #expect(manifest.bundle.uncompressedBytes == (try Data(contentsOf: Fixtures.miniBundle)).count)
        #expect(manifest.bundle.sha256.count == 64)
        #expect(manifest.bundle.uncompressedSHA256.count == 64)
    }
}

@Suite struct FixtureFormatTests {
    /// The published download is an .xz file. This proves the system
    /// Compression framework can decode what Python's `lzma` module writes.
    @Test func xzDecodesWithTheSystemFramework() throws {
        let compressed = try Data(contentsOf: Fixtures.miniBundleXZ) as NSData
        let decoded = try compressed.decompressed(using: .lzma) as Data
        #expect(decoded == (try Data(contentsOf: Fixtures.miniBundle)))
    }
}

@Suite struct SavedTripStoreTests {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "torrens-tests-\(UUID().uuidString)").appending(path: "saved-trips.json")
    }

    private func trip(_ origin: Place, _ destination: Place) -> SavedTrip {
        SavedTrip(origin: origin, destination: destination, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func startsEmptyAndPersistsAcrossInstances() async throws {
        let file = temporaryFile()
        let store = SavedTripStore(fileURL: file)
        #expect(await store.all().isEmpty)
        let saved = trip(PreviewTimetable.city, PreviewTimetable.hilltop)
        try await store.add(saved)
        #expect(await SavedTripStore(fileURL: file).all() == [saved])
    }

    @Test func updateRemoveAndMove() async throws {
        let store = SavedTripStore(fileURL: temporaryFile())
        let a = trip(PreviewTimetable.city, PreviewTimetable.hilltop)
        let b = trip(PreviewTimetable.city, PreviewTimetable.midway)
        let c = trip(PreviewTimetable.kingStreet, PreviewTimetable.interchange)
        for item in [a, b, c] { try await store.add(item) }

        try await store.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(await store.all().map(\.id) == [b.id, c.id, a.id])
        try await store.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(await store.all().map(\.id) == [a.id, b.id, c.id])

        try await store.update(b.reversed())
        #expect(await store.all()[1].origin == PreviewTimetable.midway)

        try await store.remove(id: a.id)
        #expect(await store.all().map(\.id) == [b.id, c.id])
    }

    @Test func collectionsAreSavedRenamedMergedAndEmptied() async throws {
        let file = temporaryFile()
        let store = SavedTripStore(fileURL: file)
        let a = trip(PreviewTimetable.city, PreviewTimetable.hilltop)
        let b = trip(PreviewTimetable.city, PreviewTimetable.midway)
        let c = trip(PreviewTimetable.kingStreet, PreviewTimetable.interchange)
        for item in [a, b, c] { try await store.add(item) }
        #expect(await store.all().allSatisfy { $0.collection == nil })

        try await store.setCollection("  Work ", forTrip: a.id)
        try await store.setCollection("Work", forTrip: b.id)
        try await store.setCollection("Weekend", forTrip: c.id)
        try await store.setCollection("Nowhere", forTrip: UUID())
        #expect(await SavedTripStore(fileURL: file).all().map(\.collection) == ["Work", "Work", "Weekend"])

        // Reversing a trip keeps it where it is.
        try await store.update(await store.all()[0].reversed())
        #expect(await store.all()[0].origin == PreviewTimetable.hilltop)
        #expect(await store.all()[0].collection == "Work")

        try await store.renameCollection("Work", to: "Office")
        #expect(await store.all().map(\.collection) == ["Office", "Office", "Weekend"])
        // Another collection's name merges the two.
        try await store.renameCollection("Weekend", to: "Office")
        #expect(await store.all().map(\.collection) == ["Office", "Office", "Office"])
        try await store.setCollection("   ", forTrip: b.id)
        #expect(await store.all().map(\.collection) == ["Office", nil, "Office"])
        // Emptying a collection keeps its trips.
        try await store.renameCollection("Office", to: nil)
        #expect(await store.all().map(\.id) == [a.id, b.id, c.id])
        #expect(await store.all().allSatisfy { $0.collection == nil })
    }

    @Test func aFileFromBeforeCollectionsStillLoads() async throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = """
            {"version": 1, "trips": [{"id": "5F0E5B5E-6C4B-4B38-9B4E-0D2A6C1C3F11", "createdAt": "2027-01-05T00:00:00Z",
              "origin": {"id": 100, "name": "City Station", "isStation": true, "modes": 2},
              "destination": {"id": 501, "name": "Hilltop Station", "isStation": true, "modes": 2}}]}
            """
        try Data(old.utf8).write(to: file)
        let trips = await SavedTripStore(fileURL: file).all()
        #expect(trips.map(\.origin.id) == [100])
        #expect(trips.map(\.collection) == [nil])
    }

    @Test func setOrderPutsNamedTripsFirstInThatOrder() async throws {
        let store = SavedTripStore(fileURL: temporaryFile())
        let a = trip(PreviewTimetable.city, PreviewTimetable.hilltop)
        let b = trip(PreviewTimetable.city, PreviewTimetable.midway)
        let c = trip(PreviewTimetable.kingStreet, PreviewTimetable.interchange)
        for item in [a, b, c] { try await store.add(item) }

        try await store.setOrder([c.id, a.id, b.id])
        #expect(await store.all().map(\.id) == [c.id, a.id, b.id])
        // A trip that is not named keeps its place after the others.
        try await store.setOrder([b.id, UUID()])
        #expect(await store.all().map(\.id) == [b.id, c.id, a.id])
    }

    @Test func unreadableFileIsSetAsideNotOverwritten() async throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        let store = SavedTripStore(fileURL: file)
        #expect(await store.all().isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.appendingPathExtension("corrupt").path))
    }
}

@Suite struct PreviewSupportTests {
    @Test func previewTimetableIsPredictable() async throws {
        let timetable = PreviewTimetable()
        let after = Date(timeIntervalSince1970: 1_800_000_100)
        let departures = try await timetable.departures(from: PreviewTimetable.city, to: PreviewTimetable.hilltop, routes: nil, after: after, limit: 3)
        #expect(departures.count == 3)
        #expect(departures[0].departure >= after)
        #expect(departures[1].departure.timeIntervalSince(departures[0].departure) == 900)
        #expect(departures[0].arrival.timeIntervalSince(departures[0].departure) == 1200)
        #expect(departures[0].route.id == "HILL")
        #expect(try await timetable.departures(from: PreviewTimetable.city, to: PreviewTimetable.hilltop, routes: ["B1"], after: after, limit: 3).isEmpty)
        #expect(try await timetable.destinations(from: PreviewTimetable.city).map(\.id) == [501, 500])
        await #expect(throws: TorrensError.checksumMismatch) {
            try await PreviewTimetable(failure: .checksumMismatch).info()
        }
    }

    @MainActor @Test func bootstrapOpensTheInstalledBundle() async throws {
        let empty = AppServices.preview(timetable: nil)
        await empty.bootstrap()
        #expect(empty.timetable == nil)

        let installed = AppServices.preview(timetable: nil, updater: PreviewUpdater(installed: Fixtures.miniBundle))
        await installed.bootstrap()
        #expect(installed.timetable != nil)
    }
}
