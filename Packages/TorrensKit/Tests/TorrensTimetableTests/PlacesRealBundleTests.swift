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
