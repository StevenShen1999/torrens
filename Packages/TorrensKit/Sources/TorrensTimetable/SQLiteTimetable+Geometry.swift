import Foundation
import TorrensCore

extension SQLiteTimetable {
    /// The part of the trip's line (the bundle's `shape` tables) between the
    /// two stops. A trip without a line, or with one that cannot be read or
    /// does not reach both stops, gets the positions of its stops from
    /// `boardSequence` to `alightSequence` instead: bad line data never
    /// throws, so that the map can still draw.
    public func path(tripID: Int, serviceDate: ServiceDate, from boardSequence: Int, to alightSequence: Int) async throws -> [Coordinate] {
        guard boardSequence >= 0, boardSequence < alightSequence else { return [] }
        // A pattern's stop sequences count up from 0 without gaps.
        let sql = "SELECT t.pattern, (SELECT MAX(seq) FROM pattern_stop WHERE pattern_id = t.pattern) FROM trip t WHERE t.id = ?1"
        let trips = try database.rows(sql, [.int(tripID)]) { (pattern: $0.int(0), lastSequence: $0.optionalInt(1)) }
        guard let trip = trips.first, let lastSequence = trip.lastSequence, alightSequence <= lastSequence else { return [] }

        if let path = line(ofTrip: tripID)?.path(from: boardSequence, to: alightSequence) {
            return path
        }
        return try stopPositions(ofPattern: trip.pattern, from: boardSequence, to: alightSequence)
    }

    public func coordinates(ofStops ids: [Int]) async throws -> [Int: Coordinate] {
        guard !ids.isEmpty else { return [:] }
        var bindings = SQLBindings()
        let list = bindings.list(Set(ids).sorted().map(SQLValue.int))
        let rows = try database.rows("SELECT id, lat, lon FROM stop WHERE id IN (\(list))", bindings.values) { row in
            (row.int(0), Coordinate(latitude: row.double(1), longitude: row.double(2)))
        }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    /// The line a trip follows: its own (`trip_shape`) if it has one, else its
    /// pattern's (`pattern_shape`). Nil when it has neither, or the line
    /// cannot be read. Decoded lines stay in `geometryCache`.
    func line(ofTrip tripID: Int) -> RouteLine? {
        let sql = """
            SELECT COALESCE(
                (SELECT shape_id FROM trip_shape WHERE trip_id = t.id),
                (SELECT shape_id FROM pattern_shape WHERE pattern_id = t.pattern))
            FROM trip t WHERE t.id = ?1
            """
        guard let found = try? database.rows(sql, [.int(tripID)], { $0.optionalInt(0) }).first, let shapeID = found else { return nil }

        let cache = geometryCache ?? GeometryCache()
        geometryCache = cache
        return cache.line(shapeID) {
            let lines = try? database.rows("SELECT points, stops FROM shape WHERE id = ?1", [.int(shapeID)]) { row in
                RouteLine(points: row.data(0), stops: row.data(1))
            }
            return lines?.first ?? nil
        }
    }

    /// The positions of a pattern's stops from sequence `first` to `last`, in
    /// order: straight lines between the stops, for a trip without a line.
    private func stopPositions(ofPattern pattern: Int, from first: Int, to last: Int) throws -> [Coordinate] {
        let sql = """
            SELECT s.lat, s.lon
            FROM pattern_stop ps
            JOIN stop s ON s.id = ps.stop_id
            WHERE ps.pattern_id = ?1 AND ps.seq BETWEEN ?2 AND ?3
            ORDER BY ps.seq
            """
        let points = try database.rows(sql, [.int(pattern), .int(first), .int(last)]) { row in
            Coordinate(latitude: row.double(0), longitude: row.double(1))
        }
        // Both ends must exist, or a sequence was out of range.
        return points.count == last - first + 1 ? points : []
    }
}
