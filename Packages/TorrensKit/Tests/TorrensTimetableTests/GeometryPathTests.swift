import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// `path` on the mini bundle. `Tests/Fixtures/README.md`, section "Route
/// lines", lists the lines and the worked legs these tests expect.
@Suite struct GeometryPathTests {
    let timetable: SQLiteTimetable
    let monday = day(20270104)

    init() throws {
        timetable = try Mini.timetable()
    }

    private func path(_ tripID: Int, _ from: Int, _ to: Int, in timetable: SQLiteTimetable? = nil) async throws -> [Coordinate] {
        try await (timetable ?? self.timetable).path(tripID: tripID, serviceDate: monday, from: from, to: to)
    }

    /// The positions of the stops themselves, in the order given.
    private func positions(_ ids: Int..., in timetable: SQLiteTimetable? = nil) async throws -> [Coordinate] {
        let found = try await (timetable ?? self.timetable).coordinates(ofStops: ids)
        return try ids.map { try #require(found[$0]) }
    }

    // MARK: Lines

    @Test func everyLineOfTheBundle() async throws {
        #expect(await timetable.line(ofTrip: 1002) == RouteLine(points: MiniLines.shape1, stops: [0, 3, 5]))
        #expect(await timetable.line(ofTrip: 2002) == RouteLine(points: MiniLines.shape2, stops: [0, 2, 5]))
        #expect(await timetable.line(ofTrip: 3001) == RouteLine(points: MiniLines.shape3, stops: [0, 2, 4, 6, 8]))
        #expect(await timetable.line(ofTrip: 3101) == RouteLine(points: MiniLines.shape4, stops: [0, 2, 4, 6, 8]))
        #expect(await timetable.line(ofTrip: 4001) == RouteLine(points: MiniLines.shape5, stops: [1, 3, 5]))
    }

    @Test(arguments: [
        (1001, 1), (1002, 1), (1003, 1), (1004, 1), (1201, 1), (1101, 1), (1301, 1), (2001, 2), (2002, 2), (2101, 2), (3001, 3), (3002, 3), (3101, 4),
        (4001, 5),
    ])
    func whichLineEachTripFollows(tripID: Int, shape: Int) async throws {
        let lines = [1: MiniLines.shape1, 2: MiniLines.shape2, 3: MiniLines.shape3, 4: MiniLines.shape4, 5: MiniLines.shape5]
        #expect(await timetable.line(ofTrip: tripID)?.points == lines[shape])
    }

    @Test func tripWithoutALineHasNone() async throws {
        #expect(await timetable.line(ofTrip: 5001) == nil)
        #expect(await timetable.line(ofTrip: 4242) == nil)
    }

    // MARK: Worked legs

    @Test func busBetweenTwoStopsInTheMiddle() async throws {
        let expected = line((-34.93000, 138.60100), (-34.93800, 138.60150), (-34.94499, 138.60310), (-34.95300, 138.60500), (-34.96000, 138.60600))
        #expect(try await path(3001, 1, 3) == expected)
    }

    @Test func tripWithALineOfItsOwn() async throws {
        // Trip 3101 is the only row of trip_shape: the detour, not its pattern's line.
        let expected = line((-34.93000, 138.60100), (-34.93800, 138.60150), (-34.94499, 138.60310), (-34.95300, 138.60900), (-34.96000, 138.60600))
        #expect(try await path(3101, 1, 3) == expected)
        #expect(try await path(3101, 0, 4) == MiniLines.shape4)
        // Away from the detour the two lines are the same.
        #expect(try await path(3101, 0, 2) == path(3001, 0, 2))
        #expect(try await path(3101, 2, 3) != path(3001, 2, 3))
    }

    @Test func trainLegs() async throws {
        #expect(try await path(1002, 0, 1) == Array(MiniLines.shape1.prefix(4)))
        #expect(try await path(1002, 1, 2) == Array(MiniLines.shape1.suffix(3)))
        #expect(try await path(2002, 0, 1) == Array(MiniLines.shape2.prefix(3)))
    }

    @Test func lineThatRunsPastItsFirstAndLastStop() async throws {
        #expect(try await path(4001, 0, 2) == Array(MiniLines.shape5[1...5]))
        #expect(try await path(4001, 0, 1) == Array(MiniLines.shape5[1...3]))
        #expect(try await path(4001, 1, 2) == Array(MiniLines.shape5[3...5]))
    }

    @Test func tripWithoutAShapeFollowsItsPattern() async throws {
        // Trip 1301 has no shape in the feed, trip 1101 a copy of the pattern's.
        #expect(try await path(1301, 0, 2) == MiniLines.shape1)
        #expect(try await path(1301, 0, 1) == Array(MiniLines.shape1.prefix(4)))
        #expect(try await path(1101, 1, 2) == Array(MiniLines.shape1.suffix(3)))
    }

    @Test func tripWithoutALineJoinsItsStops() async throws {
        let expected = line((-34.9211, 138.5959), (-33.5000, 138.0000))
        #expect(try await path(5001, 0, 1) == expected)
        #expect(try await positions(100, 401) == expected)
    }

    @Test func firstStopLastStopOneSegmentAndTheWholeTrip() async throws {
        // From the first stop.
        #expect(try await path(3001, 0, 1) == Array(MiniLines.shape3[0...2]))
        // To the last stop.
        #expect(try await path(3001, 3, 4) == Array(MiniLines.shape3[6...8]))
        // The whole trip.
        #expect(try await path(3001, 0, 4) == MiniLines.shape3)
        #expect(try await path(2002, 0, 2) == MiniLines.shape2)
        // Every leg between neighbouring stops; together they are the line.
        var joined: [Coordinate] = []
        for sequence in 0..<4 {
            let leg = try await path(3001, sequence, sequence + 1)
            #expect(leg == Array(MiniLines.shape3[(sequence * 2)...(sequence * 2 + 2)]))
            joined += joined.isEmpty ? leg : Array(leg.dropFirst())
        }
        #expect(joined == MiniLines.shape3)
    }

    @Test func legEndsOnTheLineNotAtTheStop() async throws {
        // The line passes stop 201 eleven metres from the stop's own position.
        let leg = try await path(1002, 1, 2)
        let stop = try await positions(201)[0]
        #expect(stop == Coordinate(latitude: -34.9501, longitude: 138.6001))
        #expect(leg.first == Coordinate(latitude: -34.95007, longitude: 138.60022))
        #expect(!leg.contains(stop))
        #expect(try await path(1002, 0, 1).last == leg.first)
    }

    @Test func serviceDateDoesNotChangeTheLine() async throws {
        let other = try await timetable.path(tripID: 3001, serviceDate: day(20270430), from: 1, to: 3)
        #expect(try await path(3001, 1, 3) == other)
    }

    // MARK: Empty cases

    @Test(arguments: [1002, 3101, 5001])
    func nothingForLegsThatAreNotLegs(tripID: Int) async throws {
        // Trip 1002 has three stops, 3101 five, and 5001 two and no line.
        let last = tripID == 3101 ? 4 : tripID == 5001 ? 1 : 2
        #expect(try await !path(tripID, 0, last).isEmpty)
        // Not forwards.
        #expect(try await path(tripID, 1, 0).isEmpty)
        #expect(try await path(tripID, last, 0).isEmpty)
        #expect(try await path(tripID, 0, 0).isEmpty)
        #expect(try await path(tripID, last, last).isEmpty)
        // Out of range.
        #expect(try await path(tripID, 0, last + 1).isEmpty)
        #expect(try await path(tripID, 0, 7).isEmpty)
        #expect(try await path(tripID, last, last + 1).isEmpty)
        #expect(try await path(tripID, last + 1, last + 2).isEmpty)
        #expect(try await path(tripID, -1, last).isEmpty)
        #expect(try await path(tripID, -2, -1).isEmpty)
        #expect(try await path(tripID, 0, Int.max).isEmpty)
        #expect(try await path(tripID, Int.min, 0).isEmpty)
    }

    @Test func nothingForAnUnknownTrip() async throws {
        #expect(try await path(4242, 0, 1).isEmpty)
        #expect(try await path(0, 0, 1).isEmpty)
        #expect(try await path(-1, 0, 1).isEmpty)
    }

    // MARK: Stop positions

    @Test func coordinatesOfStops() async throws {
        let stops = try await timetable.coordinates(ofStops: [100, 201, 203, 999, 201])
        #expect(stops.keys.sorted() == [100, 201, 203])
        #expect(stops[100] == Coordinate(latitude: -34.9211, longitude: 138.5959))
        #expect(stops[201] == Coordinate(latitude: -34.9501, longitude: 138.6001))
        #expect(try await timetable.coordinates(ofStops: []).isEmpty)
        #expect(try await timetable.coordinates(ofStops: [999]).isEmpty)
    }

    // MARK: Damaged lines

    /// Trip 1002 (stops 100, 201, 203) in a copy of the bundle that `sql` has
    /// changed: every leg must be the straight line between its stops.
    private func expectStraightLegs(after sql: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await withChangedBundle(sql) { url in
            let changed = try SQLiteTimetable(url: url)
            let stops = try await positions(100, 201, 203, in: changed)
            #expect(try await path(1002, 0, 1, in: changed) == Array(stops[0...1]), sourceLocation: sourceLocation)
            #expect(try await path(1002, 1, 2, in: changed) == Array(stops[1...2]), sourceLocation: sourceLocation)
            #expect(try await path(1002, 0, 2, in: changed) == stops, sourceLocation: sourceLocation)
            // The empty cases stay empty.
            #expect(try await path(1002, 2, 1, in: changed).isEmpty, sourceLocation: sourceLocation)
            #expect(try await path(1002, 0, 3, in: changed).isEmpty, sourceLocation: sourceLocation)
            // Other lines are not affected.
            #expect(try await path(2002, 0, 2, in: changed) == MiniLines.shape2, sourceLocation: sourceLocation)
        }
    }

    @Test func stopsBlobTooShortForThePattern() async throws {
        // Two indexes for a pattern of three stops.
        try await withChangedBundle("UPDATE shape SET stops = x'0003' WHERE id = 1") { url in
            let changed = try SQLiteTimetable(url: url)
            let stops = try await positions(100, 201, 203, in: changed)
            // The leg the line still covers.
            #expect(try await path(1002, 0, 1, in: changed) == Array(MiniLines.shape1.prefix(4)))
            // The legs it does not: the stops, joined.
            #expect(try await path(1002, 1, 2, in: changed) == Array(stops[1...2]))
            #expect(try await path(1002, 0, 2, in: changed) == stops)
            #expect(try await path(1002, 0, 3, in: changed).isEmpty)
        }
        try await expectStraightLegs(after: "UPDATE shape SET stops = x'00' WHERE id = 1")
        try await expectStraightLegs(after: "UPDATE shape SET stops = x'' WHERE id = 1")
    }

    @Test func stopIndexPastTheEndOfThePoints() async throws {
        // The line has six points, 0 to 5.
        try await withChangedBundle("UPDATE shape SET stops = x'000303' WHERE id = 1") { url in
            let changed = try SQLiteTimetable(url: url)
            let stops = try await positions(100, 201, 203, in: changed)
            #expect(try await path(1002, 0, 1, in: changed) == Array(MiniLines.shape1.prefix(4)))
            #expect(try await path(1002, 1, 2, in: changed) == Array(stops[1...2]))
            #expect(try await path(1002, 0, 2, in: changed) == stops)
        }
        try await expectStraightLegs(after: "UPDATE shape SET stops = x'060000' WHERE id = 1")
        try await expectStraightLegs(after: "UPDATE shape SET stops = x'00ffffffffffffffffff01' WHERE id = 1")
    }

    @Test func blobsThatCannotBeDecoded() async throws {
        // Cut in the middle of a number.
        try await expectStraightLegs(after: "UPDATE shape SET points = x'9ba4aa038cec9b0df3' WHERE id = 1")
        // A latitude without a longitude.
        try await expectStraightLegs(after: "UPDATE shape SET points = x'9ba4aa038cec9b0df30d' WHERE id = 1")
        // A trailing byte after the last point.
        try await expectStraightLegs(after: "UPDATE shape SET points = points || x'80' WHERE id = 1")
        try await expectStraightLegs(after: "UPDATE shape SET points = points || x'02' WHERE id = 1")
        // Empty.
        try await expectStraightLegs(after: "UPDATE shape SET points = x'' WHERE id = 1")
        // Not on Earth.
        try await expectStraightLegs(after: "UPDATE shape SET points = x'feffffffffffffffff01' || points WHERE id = 1")
        // A stops blob that ends in the middle of a number.
        try await expectStraightLegs(after: "UPDATE shape SET stops = x'000382' WHERE id = 1")
        // Text where the blobs should be.
        try await expectStraightLegs(after: "UPDATE shape SET points = 'not a line', stops = 'at all' WHERE id = 1")
    }

    @Test func lineRowsThatAreMissing() async throws {
        try await expectStraightLegs(after: "DELETE FROM shape WHERE id = 1")
        try await expectStraightLegs(after: "DELETE FROM pattern_shape WHERE shape_id = 1")
        // The trip's own line wins over its pattern's, even when it is missing.
        try await withChangedBundle("INSERT INTO trip_shape VALUES (1002, 99)") { url in
            let changed = try SQLiteTimetable(url: url)
            #expect(try await path(1002, 0, 2, in: changed) == positions(100, 201, 203, in: changed))
            #expect(try await path(1001, 0, 2, in: changed) == MiniLines.shape1)
        }
        // A bundle without the tables still draws.
        try await withChangedBundle("DROP TABLE shape") { url in
            let changed = try SQLiteTimetable(url: url)
            #expect(try await path(1002, 0, 2, in: changed) == positions(100, 201, 203, in: changed))
            #expect(try await path(3001, 0, 1, in: changed) == positions(301, 302, in: changed))
        }
        try await withChangedBundle("DROP TABLE trip_shape; DROP TABLE pattern_shape") { url in
            let changed = try SQLiteTimetable(url: url)
            #expect(try await path(3101, 3, 4, in: changed) == positions(304, 305, in: changed))
            #expect(try await path(3101, 4, 3, in: changed).isEmpty)
        }
    }

    @Test func stopsThatShareAnIndex() async throws {
        // Stops 201 and 203 at the same point of the line.
        try await withChangedBundle("UPDATE shape SET stops = x'000300' WHERE id = 1") { url in
            let changed = try SQLiteTimetable(url: url)
            #expect(try await path(1002, 1, 2, in: changed) == [MiniLines.shape1[3]])
            #expect(try await path(1002, 0, 2, in: changed) == Array(MiniLines.shape1.prefix(4)))
        }
    }

    @Test func tripMovedToAnotherLine() async throws {
        // Any trip can be listed in trip_shape, and its pattern's line no longer counts.
        try await withChangedBundle("INSERT INTO trip_shape VALUES (3001, 4)") { url in
            let changed = try SQLiteTimetable(url: url)
            #expect(try await path(3001, 0, 4, in: changed) == MiniLines.shape4)
            #expect(try await path(3002, 0, 4, in: changed) == MiniLines.shape3)
        }
    }
}
