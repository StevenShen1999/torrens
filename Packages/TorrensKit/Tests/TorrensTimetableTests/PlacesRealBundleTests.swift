import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// Search on a real compiled timetable, named by `TORRENS_REAL_BUNDLE` as
/// for `GeometryRealBundleTests`. Lines that start with `[search]` in the
/// output are the report.
@Suite(.enabled(if: RealBundle.url != nil, "set TORRENS_REAL_BUNDLE to the path of a bundle to run these"), .serialized)
struct PlacesRealBundleTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try SQLiteTimetable(url: try #require(RealBundle.url))
    }

    @Test func aStreetTypeFindsTheSameStopsEitherWay() async throws {
        let short = try await timetable.searchPlaces(matching: "wright rd", limit: 50)
        let long = try await timetable.searchPlaces(matching: "wright road", limit: 50)
        #expect(!short.isEmpty)
        #expect(short == long)
        #expect(short.allSatisfy { $0.name.localizedCaseInsensitiveContains("Wright Rd") })
        // Every step of typing it finds stops in Wright Rd first.
        for text in ["wright r", "wright ro", "wright roa"] {
            let found = try await timetable.searchPlaces(matching: text, limit: 5)
            #expect(found.first?.name.localizedCaseInsensitiveContains("Wright Rd") == true, "searching for \(text)")
        }
    }

    @Test func aSuburbFindsItsStops() async throws {
        let found = try await timetable.searchPlaces(matching: "para vista", limit: 500)
        #expect(found.count > 5)
        #expect(found.allSatisfy { ($0.name + " " + ($0.detail ?? "")).localizedCaseInsensitiveContains("Para Vista") })
        let both = try await timetable.searchPlaces(matching: "wright road para vista", limit: 50)
        #expect(!both.isEmpty)
        #expect(both.allSatisfy { $0.name.contains("Wright Rd") && $0.detail?.contains("Para Vista") == true })
    }

    @Test func aSearchIsQuick() async throws {
        let clock = ContinuousClock()
        let first = try await clock.measure { _ = try await timetable.searchPlaces(matching: "s", limit: 20) }
        var worst = Duration.zero
        for text in ["s", "st", "stop 1", "road", "adelaide", "king william", "wright road para vista", "zzzz qqqq"] {
            let took = try await clock.measure { _ = try await timetable.searchPlaces(matching: text, limit: 20) }
            worst = max(worst, took)
        }
        print("[search] first search, with loading: \(first); worst later search: \(worst)")
        #expect(worst < .milliseconds(100))
    }
}

/// Lines on a real compiled timetable (feed 1734).
@Suite(.enabled(if: RealBundle.url != nil, "set TORRENS_REAL_BUNDLE to the path of a bundle to run these"), .serialized)
struct LinesRealBundleTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try SQLiteTimetable(url: try #require(RealBundle.url))
    }

    @Test func aBusNumberFindsItsLineAndItsVariants() async throws {
        let found = try await timetable.searchRoutes(matching: "506", limit: 5).map(\.shortName)
        #expect(found.first == "506")
        #expect(found.contains("506H"))
        #expect(found.allSatisfy { $0.hasPrefix("506") })
    }

    @Test func aTrainLineIsFoundByNameAndByCode() async throws {
        #expect(try await timetable.searchRoutes(matching: "gawc", limit: 5).map(\.shortName) == ["GAWC"])
        #expect(try await timetable.searchRoutes(matching: "gaw", limit: 5).map(\.shortName).prefix(2) == ["GAW", "GAWC"])
        let byName = try await timetable.searchRoutes(matching: "gawler", limit: 5).map(\.shortName)
        #expect(byName.prefix(2) == ["GAW", "GAWC"])
        #expect(try await timetable.searchRoutes(matching: "outer harbor", limit: 5).map(\.shortName).first == "OUTHA")
        #expect(try await timetable.searchRoutes(matching: "belair", limit: 5).map(\.shortName).first == "BEL")
    }

    @Test func aTrainLineListsEveryStationOnceInOrder() async throws {
        let found = try await timetable.stops(onRoute: "GAWC")
        #expect(found.count == 1)
        let names = try #require(found.first).stops.map(\.name)
        print("[lines] GAWC: \(names.count) stations: \(names.joined(separator: ", "))")
        #expect(Set(names).count == names.count)
        #expect(names.contains("Adelaide Railway Station"))
        #expect(names.contains("Gawler Central Railway Station"))
        #expect([names.first, names.last].contains("Adelaide Railway Station"))
        #expect([names.first, names.last].contains("Gawler Central Railway Station"))
    }

    @Test func aBusLineListsItsStopsByDirection() async throws {
        let found = try await timetable.stops(onRoute: "506")
        print(
            "[lines] 506: "
                + found.map { "to \($0.headsign): \($0.stops.count) stops, \($0.stops.first?.name ?? "") ... \($0.stops.last?.name ?? "")" }.joined(
                    separator: "; "))
        #expect(found.count == 2)
        for direction in found {
            #expect(!direction.headsign.isEmpty)
            #expect(direction.stops.count > 10)
            #expect(Set(direction.stops.map(\.id)).count == direction.stops.count)
        }
    }

    @Test func lineSearchesAreQuick() async throws {
        let clock = ContinuousClock()
        var worst = Duration.zero
        for text in ["5", "506", "gawler", "city", "interchange to city"] {
            worst = max(worst, try await clock.measure { _ = try await timetable.searchRoutes(matching: text, limit: 5) })
        }
        var slowest = Duration.zero
        for route in ["506", "GAWC", "J1", "300", "H30"] {
            slowest = max(slowest, try await clock.measure { _ = try await timetable.stops(onRoute: route) })
        }
        print("[lines] worst line search: \(worst); slowest list of a line's stops: \(slowest)")
        #expect(worst < .milliseconds(50))
        #expect(slowest < .milliseconds(250))
    }
}
