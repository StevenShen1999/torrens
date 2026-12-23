import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

@Suite struct GeometryCacheTests {
    private let monday = day(20270104)

    private func someLine(_ id: Int) -> RouteLine {
        RouteLine(points: [Coordinate(latitude: Double(id), longitude: 0), Coordinate(latitude: Double(id), longitude: 1)], stops: [0, 1])
    }

    // MARK: The cache on its own

    @Test func aLineIsLoadedOnce() {
        let cache = GeometryCache()
        #expect(cache.count == 0)
        #expect(cache.line(7) { someLine(7) } == someLine(7))
        #expect(
            cache.line(7) {
                Issue.record("loaded again"); return nil
            } == someLine(7))
        #expect(cache.loadCount == 1)
        #expect(cache.count == 1)
        #expect(cache.holds(7))
        #expect(!cache.holds(8))
    }

    @Test func aLineThatCannotBeReadIsNotTriedAgain() {
        let cache = GeometryCache()
        #expect(cache.line(7) { nil } == nil)
        #expect(
            cache.line(7) {
                Issue.record("loaded again"); return someLine(7)
            } == nil)
        #expect(cache.loadCount == 1)
        #expect(cache.holds(7))
    }

    @Test func theBoundHolds() {
        let cache = GeometryCache(capacity: 3)
        for id in 1...10 {
            #expect(cache.line(id) { someLine(id) } == someLine(id))
            #expect(cache.count == min(id, 3))
        }
        #expect(cache.loadCount == 10)
        #expect((1...10).filter(cache.holds) == [8, 9, 10])
    }

    @Test func theLineUnusedForLongestMakesRoom() {
        let cache = GeometryCache(capacity: 2)
        _ = cache.line(1) { someLine(1) }
        _ = cache.line(2) { someLine(2) }
        // Line 1 is used again, so 2 is now the older one.
        _ = cache.line(1) { nil }
        _ = cache.line(3) { someLine(3) }
        #expect((1...3).filter(cache.holds) == [1, 3])
        #expect(cache.line(1) { nil } == someLine(1))
        // Line 2 has to be loaded again, and pushes out 3.
        #expect(cache.line(2) { someLine(2) } == someLine(2))
        #expect((1...3).filter(cache.holds) == [1, 2])
        #expect(cache.loadCount == 4)
        #expect(cache.count == 2)
    }

    @Test func defaultAndSmallestSize() {
        let cache = GeometryCache()
        #expect(cache.capacity == 32)
        for id in 1...100 { _ = cache.line(id) { someLine(id) } }
        #expect(cache.count == 32)
        #expect((1...100).filter(cache.holds) == Array(69...100))

        // A cache always has room for the line being asked for.
        let tiny = GeometryCache(capacity: 0)
        #expect(tiny.capacity == 1)
        #expect(tiny.line(1) { someLine(1) } == someLine(1))
        #expect(tiny.line(2) { someLine(2) } == someLine(2))
        #expect(tiny.count == 1)
    }

    // MARK: Through the timetable

    @Test func sameLineAskedTwiceIsDecodedOnce() async throws {
        let timetable = try Mini.timetable()
        #expect(await timetable.lineLoadCount == 0)
        let first = try await timetable.path(tripID: 1002, serviceDate: monday, from: 0, to: 1)
        #expect(await timetable.lineLoadCount == 1)
        // The same leg, another leg, and other trips on the same line.
        #expect(try await timetable.path(tripID: 1002, serviceDate: monday, from: 0, to: 1) == first)
        _ = try await timetable.path(tripID: 1002, serviceDate: monday, from: 1, to: 2)
        _ = try await timetable.path(tripID: 1001, serviceDate: monday, from: 0, to: 2)
        _ = try await timetable.path(tripID: 1301, serviceDate: day(20270105), from: 0, to: 2)
        #expect(await timetable.lineLoadCount == 1)
        #expect(await timetable.heldLineCount == 1)

        // Trips 3001 and 3101 share a pattern and follow different lines.
        _ = try await timetable.path(tripID: 3001, serviceDate: monday, from: 0, to: 4)
        _ = try await timetable.path(tripID: 3101, serviceDate: monday, from: 0, to: 4)
        _ = try await timetable.path(tripID: 3002, serviceDate: monday, from: 1, to: 2)
        _ = try await timetable.path(tripID: 3101, serviceDate: monday, from: 2, to: 3)
        #expect(await timetable.lineLoadCount == 3)
        #expect(await timetable.heldLineCount == 3)
    }

    @Test func requestsThatNeedNoLineDecodeNothing() async throws {
        let timetable = try Mini.timetable()
        // No line, unknown trip, not a leg.
        _ = try await timetable.path(tripID: 5001, serviceDate: monday, from: 0, to: 1)
        _ = try await timetable.path(tripID: 4242, serviceDate: monday, from: 0, to: 1)
        _ = try await timetable.path(tripID: 1002, serviceDate: monday, from: 2, to: 1)
        _ = try await timetable.path(tripID: 1002, serviceDate: monday, from: 0, to: 9)
        #expect(await timetable.lineLoadCount == 0)
        #expect(await timetable.heldLineCount == 0)
    }

    @Test func damagedLineIsDecodedOnce() async throws {
        try await withChangedBundle("UPDATE shape SET points = x'80' WHERE id = 1") { url in
            let timetable = try SQLiteTimetable(url: url)
            let first = try await timetable.path(tripID: 1002, serviceDate: monday, from: 0, to: 2)
            #expect(first.count == 3)
            #expect(try await timetable.path(tripID: 1002, serviceDate: monday, from: 0, to: 2) == first)
            #expect(await timetable.lineLoadCount == 1)
        }
    }

    @Test func theBoundHoldsInTheTimetable() async throws {
        let timetable = try Mini.timetable()
        await timetable.useGeometryCache(capacity: 2)
        // Shapes 1, 2, 3, then 1 again after it was pushed out.
        let first = try await timetable.path(tripID: 1002, serviceDate: monday, from: 0, to: 2)
        _ = try await timetable.path(tripID: 2002, serviceDate: monday, from: 0, to: 2)
        #expect(await timetable.heldLineCount == 2)
        _ = try await timetable.path(tripID: 3001, serviceDate: monday, from: 0, to: 4)
        #expect(await timetable.lineLoadCount == 3)
        #expect(await timetable.heldLineCount == 2)
        #expect(try await timetable.path(tripID: 1002, serviceDate: monday, from: 0, to: 2) == first)
        #expect(await timetable.lineLoadCount == 4)
        #expect(await timetable.heldLineCount == 2)
        // All five lines, twice over.
        for tripID in [1002, 2002, 3001, 3101, 4001, 1002, 2002, 3001, 3101, 4001] {
            _ = try await timetable.path(tripID: tripID, serviceDate: monday, from: 0, to: 1)
            #expect(await timetable.heldLineCount == 2)
        }
    }
}
