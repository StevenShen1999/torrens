import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// Searching for lines, and the stops of a line, on the mini bundle. Its
/// lines are HILL (train), B1 and B1X (bus) and C9 (coach).
@Suite struct LineSearchTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try Mini.timetable()
    }

    private func lines(_ text: String, limit: Int = 10) async throws -> [String] {
        try await timetable.searchRoutes(matching: text, limit: limit).map(\.id)
    }

    @Test func findsALineByItsNumberOrCode() async throws {
        #expect(try await lines("B1") == ["B1", "B1X"])
        #expect(try await lines("b1x") == ["B1X"])
        // The line called HILL, then the lines with "Hilltop" in their names.
        #expect(try await lines("hill") == ["HILL", "B1", "B1X"])
        #expect(try await lines("HILL", limit: 1) == ["HILL"])
        #expect(try await lines("c9") == ["C9"])
        // Spaces and punctuation in a code do not matter.
        #expect(try await lines("b 1") == ["B1", "B1X"])
        #expect(try await lines("b-1x") == ["B1X"])
    }

    @Test func theLineWithExactlyThatCodeComesFirst() async throws {
        #expect(try await timetable.searchRoutes(matching: "b1", limit: 1) == [Mini.b1])
    }

    @Test func findsALineByItsName() async throws {
        // "Hilltop to City" starts with it; the bus lines only have the word.
        #expect(try await lines("hilltop") == ["HILL", "B1", "B1X"])
        #expect(try await lines("farville") == ["C9"])
        #expect(try await lines("express") == ["B1X"])
        // Every line's name has "City"; the ones that start with it come first.
        #expect(try await lines("city") == ["B1", "B1X", "C9", "HILL"])
        // Among names that match alike, the train line comes before the buses.
        #expect(try await lines("to") == ["HILL", "B1", "B1X", "C9"])
        // Words in another order.
        #expect(try await lines("interchange city") == ["B1", "B1X"])
    }

    @Test func nothingMatchesNothing() async throws {
        #expect(try await lines("") == [])
        #expect(try await lines("  ") == [])
        #expect(try await lines("-") == [])
        #expect(try await lines("zz") == [])
        #expect(try await lines("b1", limit: 0) == [])
        #expect(try await lines(String(repeating: "b1 ", count: 2000)) == [])
    }

    // MARK: A line's stops

    @Test func aTrainLineListsItsStationsOnce() async throws {
        // Both directions call at City, Midway and Hilltop, by platform.
        let found = try await timetable.stops(onRoute: "HILL")
        #expect(found.map(\.headsign) == [""])
        #expect(found[0].stops == [Mini.city, Mini.midway, Mini.hilltop])
    }

    @Test func aBusLineListsItsStopsInOrder() async throws {
        let found = try await timetable.stops(onRoute: "B1")
        #expect(found.map(\.headsign) == ["Hilltop Interchange"])
        #expect(found[0].stops.map(\.id) == [301, 302, 303, 304, 305])
        // The express misses two of them.
        #expect(try await timetable.stops(onRoute: "B1X").first?.stops.map(\.id) == [301, 304, 305])
    }

    @Test func anUnknownLineHasNoStops() async throws {
        #expect(try await timetable.stops(onRoute: "NOPE").isEmpty)
    }

    // MARK: Putting patterns together

    @Test func aShortWorkingAddsNothing() {
        #expect(LineOrder.merged([[1, 2, 3, 4, 5], [2, 3, 4]]) == [1, 2, 3, 4, 5])
    }

    @Test func aBranchSitsBesideTheStretchItLeavesFrom() {
        // 6 and 7 are a detour between 2 and 4.
        #expect(LineOrder.merged([[1, 2, 3, 4, 5], [1, 2, 6, 7, 4, 5]]) == [1, 2, 6, 7, 3, 4, 5])
        // A pattern that goes on past the end.
        #expect(LineOrder.merged([[1, 2, 3], [2, 3, 8, 9]]) == [1, 2, 3, 8, 9])
        // One that starts further back.
        #expect(LineOrder.merged([[3, 4, 5], [1, 2, 3, 4]]) == [1, 2, 3, 4, 5])
        // One that shares nothing goes after the rest.
        #expect(LineOrder.merged([[1, 2], [8, 9]]) == [1, 2, 8, 9])
    }

    @Test func aStopCalledAtTwiceIsListedOnce() {
        #expect(LineOrder.merged([[1, 2, 3, 1]]) == [1, 2, 3])
        #expect(LineOrder.merged([[1, 2, 3], [4, 2, 4, 3]]) == [1, 4, 2, 3])
        #expect(LineOrder.merged([[Int]]()) == [])
    }
}
